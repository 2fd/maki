# Maki Nightly by default. For the other app: make build CHANNEL=prod
CHANNEL ?= nightly
# swiftc builds through scripts/dev.sh, and swiftpm through `swift build`.
BUILDER ?= swiftc
# The Apple team that signs. Always the same one: for the Keychain, the build of another team is another app.
CODESIGN_TEAM ?= 489WB5L6KD
# ADHOC=1 signs without a certificate: macOS asks for the password of the Keychain after each build.
ADHOC ?=

.PHONY: build open restart reset quit test clean

build:
	BUILDER=$(BUILDER) CODESIGN_TEAM=$(CODESIGN_TEAM) scripts/build-app.sh $(CHANNEL) $(if $(ADHOC),--adhoc)

# Opens the last build, or brings the app to the front if it is already open.
open:
	scripts/app.sh open $(CHANNEL)

# Builds, closes the app if it is open, and opens the new one. If the build fails, the app that is open stays as it is.
restart: build
	scripts/app.sh restart $(CHANNEL)

reset: restart

quit:
	scripts/app.sh quit $(CHANNEL)

test:
	scripts/dev.sh test-all

# Only what `make` builds. The installed app stays.
clean:
	rm -rf dist .build/app-swiftc .build/app-prod .build/app-nightly .build/dev .build/rust
