# Halyard 플러그인

[플러그인 제작 가이드 · API v1](../client/assets/HALYARD_PLUGIN_GUIDE.md)는 앱의 **설정 → 플러그인 → 플러그인 제작 가이드**에 표시되는 원본입니다. 가이드 전체를 복사하거나 Markdown 파일로 저장해 AI에게 원하는 기능과 함께 전달하세요. 플러그인이 설치되어 있지 않아도 볼 수 있습니다.

## 앱에서 AI에게 전달하기

1. **AI용 복사**를 누르면 현재 장을 포함한 문서 전체가 복사됩니다. **기기에 저장**을 누르면 같은 내용을 `HALYARD_PLUGIN_GUIDE.md`로 내보냅니다.
2. 연결된 서버의 프로젝트에 바로 두려면 **서버에 저장**을 누른 뒤 대상 폴더로 이동해 **여기에 저장**을 누르세요. 같은 이름의 기존 파일은 유지됩니다.
3. 해당 프로젝트의 채팅에서 **파일 첨부 → 프로젝트 파일 선택**으로 문서를 고르고 **첨부**를 누르세요. 입력창에 `@HALYARD_PLUGIN_GUIDE.md`가 들어갑니다. 필요한 기능과 사용할 서버 환경을 적어서 전송합니다.

## 저장소 예제

- [프로젝트 선반](../examples/plugins/project-shelf/plugin.json)은 프로젝트 추가 창의 폴더 탭을 바꾸고 사이드바에 탐색기를 추가합니다. [분류별 검색](../examples/plugins/project-shelf/search.py)은 서버의 Python 3를 사용해 ~/Pjs/분류/프로젝트 경로를 찾습니다.
- [에이전트 예제](../examples/plugins/agent-example/plugin.json)는 새 CLI 등록과 Codex 실행 방식 교체를 보여 줍니다. 커스텀 에이전트는 일반 터미널에서 실행됩니다.

서버와 같은 계정과 데이터 디렉터리로 저장소 루트에서 실행합니다. 설치 전에 코드를 검토하세요. 실행 파일은 서버 계정의 권한으로 실행됩니다.

```sh
sailboat plugin install examples/plugins/project-shelf
sailboat plugin list
```

서버를 재시작하고 앱에서 다시 연결한 뒤 **설정 → 플러그인 → 내 프로젝트 선반**을 켜세요. 다른 기기에서는 별도로 켜야 합니다. 제거하려면 `sailboat plugin remove project-shelf`를 실행한 뒤 서버를 재시작합니다.
