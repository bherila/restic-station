# GNU make 3.81 ships with macOS. Use the invoking account for builds.
.PHONY: build install test check-user

build: check-user
ifeq ($(shell uname -s),Darwin)
	./scripts/build-macos.sh -configuration Release CODE_SIGN_IDENTITY=- build
	codesign --verify --deep --strict "build.noindex/Build/Products/Release/Restic Station.app"
else
	swift build -c release
endif

install: build
	./scripts/install-local.sh

test: check-user
	swift test
	swift test --package-path Core
ifeq ($(shell uname -s),Darwin)
	./scripts/build-macos.sh CODE_SIGNING_ALLOWED=NO test
endif

check-user:
	@test -z "$$SUDO_UID" || { echo "Run make as your normal user, without sudo." >&2; exit 1; }
