package sail

import "strings"

// Template is a Sailfile to start from.
type Template struct {
	ID          string
	Name        string
	Description string
	Content     string
}

// tools are what every template installs: what Claude Code and a
// developer reach for in any project.
const tools = `RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl wget git openssh-client gnupg \
      build-essential pkg-config \
      ripgrep jq less unzip zip procps sudo locales \
 && rm -rf /var/lib/apt/lists/*
`

const header = `# Sailfile: 이 프로젝트의 개발 환경입니다 (Dockerfile 문법).
# Sailboat가 Docker 모드에서 이 파일로 이미지를 만들고, 세션마다 그 이미지의
# 컨테이너를 하나씩 띄웁니다. 프로젝트 폴더는 같은 경로로 마운트되므로
# 소스를 COPY할 필요가 없습니다. 배포용 Dockerfile과는 별개입니다.
#
# Claude Code는 서버에 설치된 것을 그대로 가져다 쓰므로 여기서 설치하지
# 않아도 됩니다. 그 실행 파일이 glibc용이라 Debian·Ubuntu 계열 이미지를
# 써야 합니다 (Alpine은 안 됩니다).
`

func sailfile(from, body string) string {
	s := header + "\nFROM " + from + "\n\n" + tools
	if body = strings.TrimSpace(body); body != "" {
		s += "\n" + body + "\n"
	}
	return s
}

// Templates are the Sailfiles the app offers a project without one. The
// first is what a scratch session without a Sailfile runs in.
var Templates = []Template{
	{
		ID: "base", Name: "기본", Description: "Debian에 git, curl, 빌드 도구만 설치합니다",
		Content: sailfile("debian:stable", ""),
	},
	{
		ID: "node", Name: "Node.js", Description: "Node.js LTS, npm, pnpm",
		Content: sailfile("node:lts", "RUN npm install -g pnpm"),
	},
	{
		ID: "python", Name: "Python", Description: "Python 3, pip, uv",
		Content: sailfile("python:3", "RUN pip install --no-cache-dir uv"),
	},
	{
		ID: "go", Name: "Go", Description: "Go 최신 안정 버전",
		Content: sailfile("golang:1", ""),
	},
	{
		ID: "rust", Name: "Rust", Description: "Rust 최신 안정 버전, cargo, clippy, rustfmt",
		Content: sailfile("rust:1", "RUN rustup component add clippy rustfmt"),
	},
	{
		ID: "java", Name: "Java", Description: "JDK 21 (Temurin), Maven, Gradle은 래퍼로",
		Content: sailfile("eclipse-temurin:21-jdk", `RUN apt-get update \
 && apt-get install -y --no-install-recommends maven \
 && rm -rf /var/lib/apt/lists/*`),
	},
	{
		ID: "fullstack", Name: "Node.js + Python", Description: "웹 프런트엔드와 Python 백엔드를 함께 쓰는 프로젝트",
		Content: sailfile("node:lts", `RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 python3-pip python3-venv \
 && rm -rf /var/lib/apt/lists/* \
 && npm install -g pnpm`),
	},
}

// Default is the Sailfile of a session that has none.
func Default() string { return Templates[0].Content }
