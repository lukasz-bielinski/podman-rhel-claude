# Build-time config (registry auth file, base image, proxy, uid/gid).
# Copy build.env.example -> build.env and edit; it is loaded here if present.
-include build.env

IMAGE      ?= claude-code:latest
BASE_IMAGE ?= registry.access.redhat.com/ubi9/ubi:latest
UID        ?= $(shell id -u)
GID        ?= $(shell id -g)

# Export so the podman subprocess sees them: REGISTRY_AUTH_FILE to pull the Red Hat base
# from registry.redhat.io, and the proxy vars (podman auto-forwards them into the build).
export REGISTRY_AUTH_FILE
export HTTP_PROXY HTTPS_PROXY NO_PROXY
export http_proxy https_proxy no_proxy

PODMAN_BUILD = podman build \
	--build-arg BASE_IMAGE=$(BASE_IMAGE) \
	--build-arg UID=$(UID) \
	--build-arg GID=$(GID) \
	-t $(IMAGE) .

.PHONY: build build-no-cache help

build:           ## Build the image (uses layer cache)
	$(PODMAN_BUILD)

build-no-cache:  ## Full rebuild from scratch, ignore cache
	$(PODMAN_BUILD) --no-cache

help:            ## Show available targets
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'
