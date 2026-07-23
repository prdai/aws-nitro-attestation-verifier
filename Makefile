GO_MODULES := client ec2 nitro-enclave
AWS_NITRO_ROOT_CERT_DIR := .cache/aws-nitro-root
AWS_NITRO_ROOT_CERT := $(AWS_NITRO_ROOT_CERT_DIR)/AWS_NitroEnclaves_Root-G1.pem
AWS_NITRO_ROOT_CERT_ZIP_ENTRY ?= root.pem
ENCLAVE_IMAGE ?= nitro-attestation-enclave:latest
ENCLAVE_EIF ?= nitro-attestation-enclave.eif
ENCLAVE_NAME ?= nitro-attestation-enclave
ENCLAVE_CID ?= 16
ENCLAVE_PORT ?= 5000
ENCLAVE_MEMORY_MIB ?= 512
ENCLAVE_CPU_COUNT ?= 1
NITRO_CLI_BLOBS ?= /usr/share/nitro_enclaves/blobs
NITRO_CLI_ARTIFACTS ?= /tmp/nitro-cli-artifacts
HTTP_ADDR ?= :8080
EC2_DEPLOY_MODE ?= git

.PHONY: local-nitro-cli-image local-runtime-image local-eif-build local-enclave-run local-server-run local-client-run
.PHONY: hooks-install go-fmt go-fmt-check go-lint go-check nitro-root-cert ec2-server-run enclave-docker-build enclave-eif-build enclave-run enclave-stop enclave-describe ec2-app-deploy ec2-app-sync-deploy infra-init infra-fmt infra-fmt-check infra-validate infra-check infra-plan infra-deploy infra-destroy infra-state infra-urls infra-ssh

hooks-install:
	git config core.hooksPath .githooks

go-fmt:
	@for module in $(GO_MODULES); do \
		echo "golangci-lint fmt $$module"; \
		(cd $$module && golangci-lint fmt --config ../.golangci.yml ./...) || exit 1; \
	done

go-fmt-check:
	@for module in $(GO_MODULES); do \
		echo "golangci-lint fmt --diff $$module"; \
		(cd $$module && golangci-lint fmt --config ../.golangci.yml --diff ./...) || exit 1; \
	done

go-lint:
	@for module in $(GO_MODULES); do \
		if find $$module -name '*.go' -type f | grep -q .; then \
			echo "golangci-lint run $$module"; \
			(cd $$module && golangci-lint run --config ../.golangci.yml ./...) || exit 1; \
		else \
			echo "golangci-lint run $$module skipped: no Go files"; \
		fi; \
	done

go-check: go-fmt-check go-lint

nitro-root-cert:
	mkdir -p $(AWS_NITRO_ROOT_CERT_DIR)
	curl -fsSL https://aws-nitro-enclaves.amazonaws.com/AWS_NitroEnclaves_Root-G1.zip -o $(AWS_NITRO_ROOT_CERT_DIR)/AWS_NitroEnclaves_Root-G1.zip
	unzip -p $(AWS_NITRO_ROOT_CERT_DIR)/AWS_NitroEnclaves_Root-G1.zip $(AWS_NITRO_ROOT_CERT_ZIP_ENTRY) > $(AWS_NITRO_ROOT_CERT)
	shasum -a 256 $(AWS_NITRO_ROOT_CERT)

ec2-server-run:
	cd ec2 && ENCLAVE_CID=$(ENCLAVE_CID) ENCLAVE_PORT=$(ENCLAVE_PORT) HTTP_ADDR=$(HTTP_ADDR) go run ./cmd/server

enclave-docker-build:
	docker build -f nitro-enclave/Dockerfile -t $(ENCLAVE_IMAGE) .

enclave-eif-build:
	mkdir -p $(NITRO_CLI_ARTIFACTS)
	NITRO_CLI_BLOBS=$(NITRO_CLI_BLOBS) NITRO_CLI_ARTIFACTS=$(NITRO_CLI_ARTIFACTS) nitro-cli build-enclave --docker-uri $(ENCLAVE_IMAGE) --output-file $(ENCLAVE_EIF)

enclave-run:
	nitro-cli run-enclave --enclave-name $(ENCLAVE_NAME) --eif-path $(ENCLAVE_EIF) --memory $(ENCLAVE_MEMORY_MIB) --cpu-count $(ENCLAVE_CPU_COUNT) --enclave-cid $(ENCLAVE_CID)

enclave-stop:
	nitro-cli terminate-enclave --enclave-name $(ENCLAVE_NAME)

enclave-describe:
	nitro-cli describe-enclaves

# --- Local QEMU runtime (no Nitro hardware required) ---
# See local/README.md. EIF build runs nitro-cli in Docker; the enclave runs
# under QEMU's nitro-enclave machine type with a mock NSM device.
LOCAL_RUN_DIR ?= local/.run
LOCAL_EIF ?= $(LOCAL_RUN_DIR)/enclave.eif

local-nitro-cli-image:
	docker build -f local/Dockerfile.nitro-cli -t nitro-cli-local local

local-runtime-image:
	docker build -f local/Dockerfile.qemu -t nitro-qemu-local .

local-eif-build: enclave-docker-build local-nitro-cli-image
	mkdir -p $(LOCAL_RUN_DIR)
	docker run --rm \
		-v /var/run/docker.sock:/var/run/docker.sock \
		-v $(PWD)/$(LOCAL_RUN_DIR):/build/out \
		nitro-cli-local build-enclave --docker-uri $(ENCLAVE_IMAGE) --output-file out/enclave.eif

# seccomp=unconfined is required because Docker's default profile denies
# AF_VSOCK sockets, which both vhost-device-vsock (forward-cid) and the
# heartbeat listener need.
local-enclave-run: local-runtime-image
	@test -e /sys/module/vsock_loopback || { echo "vsock_loopback kernel module missing: run 'sudo modprobe vsock_loopback'"; exit 1; }
	docker run --rm -it \
		$$( [ -c /dev/kvm ] && echo --device /dev/kvm ) \
		--device /dev/vsock \
		--security-opt seccomp=unconfined \
		-v $(PWD)/$(LOCAL_RUN_DIR):/vsock \
		-v $(PWD)/$(LOCAL_EIF):/eif/enclave.eif:ro \
		-e GUEST_CID=$(ENCLAVE_CID) \
		-e ENCLAVE_PORT=$(ENCLAVE_PORT) \
		nitro-qemu-local

# The enclave's vsock port is forwarded to the host loopback (CID 1), so the
# relay uses its normal AF_VSOCK dialer with ENCLAVE_CID=1.
local-server-run:
	cd ec2 && ENCLAVE_CID=1 ENCLAVE_PORT=$(ENCLAVE_PORT) ENCLAVE_DIAL_DELAY_MS=2000 HTTP_ADDR=$(HTTP_ADDR) go run ./cmd/server

local-client-run:
	cd client && go run ./cmd/request -url http://localhost:8080/attestation -insecure-skip-signature

ec2-app-deploy:
	EC2_DEPLOY_MODE=$(EC2_DEPLOY_MODE) scripts/ec2-app-deploy.sh

ec2-app-sync-deploy:
	EC2_DEPLOY_MODE=sync scripts/ec2-app-deploy.sh

infra-init:
	terraform -chdir=infra init

infra-fmt:
	terraform -chdir=infra fmt

infra-fmt-check:
	terraform -chdir=infra fmt -check -recursive

infra-validate:
	terraform -chdir=infra validate

infra-check: infra-fmt-check infra-validate infra-state

infra-plan:
	terraform -chdir=infra plan

infra-deploy:
	terraform -chdir=infra apply

infra-destroy:
	terraform -chdir=infra destroy

infra-state:
	terraform -chdir=infra state list

infra-urls:
	terraform -chdir=infra output -json ec2_attestation_urls | jq -r '.[]'

infra-ssh:
	terraform -chdir=infra output -json ssh_commands | jq -r '.[]'
