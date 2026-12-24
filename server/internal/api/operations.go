package api

import (
	"container/list"
	"crypto/sha256"
	"sync"
	"time"

	"github.com/google/uuid"

	"remotecl/server/internal/proto"
)

const operationLimit = 4096
const operationTTL = 5 * time.Minute

type operationKey struct{ device, id string }

type operation struct {
	method string
	params [sha256.Size]byte
	key    operationKey
	result *proto.Response // nil while executing
	expiry time.Time
}

type operations struct {
	mu   sync.Mutex
	byID map[operationKey]*operation
	done list.List // oldest completed result first
}

func (o *operations) status(key operationKey) any {
	o.mu.Lock()
	defer o.mu.Unlock()
	op := o.byID[key]
	if op == nil || (op.result != nil && time.Now().After(op.expiry)) {
		return map[string]string{"state": "unknown"}
	}
	if op.result == nil {
		return map[string]string{"state": "pending"}
	}
	return struct {
		State    string          `json:"state"`
		Response *proto.Response `json:"response"`
	}{"done", op.result}
}

func trackedMethod(method string) bool {
	switch method {
	case "terminal.input", "session.input", "session.key", "session.interrupt", "permission.respond":
		return true
	default:
		return false
	}
}

func (c *client) operationResponse(req proto.Request) proto.Response {
	if !c.trackOperations || !trackedMethod(req.Method) || req.OperationID == "" {
		return c.execute(req)
	}
	if _, err := uuid.Parse(req.OperationID); err != nil || len(req.OperationID) != 36 {
		return proto.Response{Error: toError(bad("invalid operation id"))}
	}
	key := operationKey{c.device.ID, req.OperationID}
	params := sha256.Sum256(req.Params)
	o := &c.hub.operations
	o.mu.Lock()
	for head := o.done.Front(); head != nil; head = o.done.Front() {
		op := head.Value.(*operation)
		if time.Now().Before(op.expiry) {
			break
		}
		delete(o.byID, op.key)
		o.done.Remove(head)
	}
	if prev := o.byID[key]; prev != nil {
		switch {
		case prev.method != req.Method || prev.params != params:
			o.mu.Unlock()
			return proto.Response{Error: toError(bad("operation id already used"))}
		case prev.result == nil:
			o.mu.Unlock()
			return proto.Response{Error: &proto.Error{Code: "operation_pending", Message: "operation still pending"}}
		default:
			res := *prev.result
			o.mu.Unlock()
			return res
		}
	}
	if len(o.byID) >= operationLimit {
		if head := o.done.Front(); head != nil {
			delete(o.byID, head.Value.(*operation).key)
			o.done.Remove(head)
		} else {
			o.mu.Unlock()
			return proto.Response{Error: &proto.Error{Code: "busy", Message: "too many operations in progress"}}
		}
	}
	op := &operation{method: req.Method, params: params, key: key}
	if o.byID == nil {
		o.byID = make(map[operationKey]*operation)
	}
	o.byID[key] = op
	o.mu.Unlock()

	res := c.execute(req)
	o.mu.Lock()
	op.result = &res
	op.expiry = time.Now().Add(operationTTL)
	o.done.PushBack(op)
	o.mu.Unlock()
	return res
}

func (c *client) execute(req proto.Request) proto.Response {
	res, err := c.handle(req)
	if err != nil {
		return proto.Response{Error: toError(err)}
	}
	return proto.Response{Result: res}
}
