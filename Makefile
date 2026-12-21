SHELL := /bin/bash
FRAPPE_DOCKER_DIR ?= frappe_docker
COMPOSE_FILE ?= docker-compose.rendered.yml
ENV_FILE ?= .env

.PHONY: help apps-json apps-json-strict clone-frappe-docker build-image render-compose \
        compose-check pull up down restart new-site install-apps migrate test-app \
        backup-db backup-full restore rollback health add-cron ssl-check logs shell

help: ## Show available commands
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2}'

apps-json: ## Convert config/apps.jsonc -> apps.json (warnings allowed for staging)
	python3 scripts/build_apps_json.py config/apps.jsonc apps.json

apps-json-strict: ## Convert & enforce pinned SHAs/tags (production CI)
	python3 scripts/build_apps_json.py --strict config/apps.jsonc apps.json

clone-frappe-docker: ## Clone & checkout pinned FRAPPE_DOCKER_REF
	@set -a && source $(ENV_FILE) && set +a && \
	if [ ! -d $(FRAPPE_DOCKER_DIR) ]; then \
		git clone https://github.com/frappe/frappe_docker.git $(FRAPPE_DOCKER_DIR); \
	fi && \
	if [ -n "$$FRAPPE_DOCKER_REF" ] && [[ "$$FRAPPE_DOCKER_REF" != REPLACE_WITH* ]]; then \
		git -C $(FRAPPE_DOCKER_DIR) fetch --depth 1 origin $$FRAPPE_DOCKER_REF && \
		git -C $(FRAPPE_DOCKER_DIR) checkout $$FRAPPE_DOCKER_REF; \
	else \
		echo "ERROR: Set pinned FRAPPE_DOCKER_REF in $(ENV_FILE)" >&2 && exit 1; \
	fi

build-image: apps-json clone-frappe-docker ## Build custom ERPNext v16 image locally
	@set -a && source $(ENV_FILE) && set +a && \
	DOCKER_BUILDKIT=1 docker build \
		--platform linux/$${TARGET_ARCH:-amd64} \
		--build-arg=FRAPPE_PATH=https://github.com/frappe/frappe \
		--build-arg=FRAPPE_BRANCH=$$FRAPPE_BRANCH \
		--build-arg=PYTHON_VERSION=$$PYTHON_VERSION \
		--build-arg=NODE_VERSION=$$NODE_VERSION \
		--secret id=apps_json,src=apps.json \
		--tag=$$CUSTOM_IMAGE:$$CUSTOM_TAG \
		--file=$(FRAPPE_DOCKER_DIR)/images/custom/Containerfile \
		$(FRAPPE_DOCKER_DIR)

render-compose: clone-frappe-docker ## Render final docker-compose.rendered.yml from profile flags
	@set -a && source $(ENV_FILE) && set +a && \
	FILES=(-f $(FRAPPE_DOCKER_DIR)/compose.yaml); \
	if [ "$${USE_EXTERNAL_DB:-false}" = "true" ]; then \
		FILES+=(-f docker/compose.external-db.yaml); \
	else \
		FILES+=(-f $(FRAPPE_DOCKER_DIR)/overrides/compose.mariadb.yaml); \
	fi; \
	FILES+=(-f $(FRAPPE_DOCKER_DIR)/overrides/compose.redis.yaml); \
	if [ "$${TLS_MODE:-http01}" = "http01" ]; then \
		FILES+=(-f docker/compose.https.yaml); \
	elif [ "$${TLS_MODE}" = "dns01" ]; then \
		FILES+=(-f docker/compose.https.yaml -f docker/compose.dns01.yaml); \
	fi; \
	FILES+=(-f docker/compose.override.yaml); \
	if [ "$${RAM_PROFILE:-8g}" = "4g" ]; then \
		FILES+=(-f docker/compose.profile-4g.yaml); \
	elif [ "$${RAM_PROFILE:-8g}" = "16g" ]; then \
		FILES+=(-f docker/compose.profile-16g.yaml); \
	fi; \
	if [ "$${TARGET_ARCH:-amd64}" = "arm64" ]; then \
		FILES+=(-f docker/compose.arm64.yaml); \
	fi; \
	if [ "$${USE_EXTERNAL_DB:-false}" != "true" ]; then \
		FILES+=(-f docker/compose.db.yaml); \
		if [ "$${RAM_PROFILE:-8g}" = "4g" ]; then \
			FILES+=(-f docker/compose.db-4g.yaml); \
		elif [ "$${RAM_PROFILE:-8g}" = "16g" ]; then \
			FILES+=(-f docker/compose.db-16g.yaml); \
		fi; \
		if [ "$${TARGET_ARCH:-amd64}" = "arm64" ]; then \
			FILES+=(-f docker/compose.db-arm64.yaml); \
		fi; \
	fi; \
	if [ "$${ENABLE_MONITORING:-false}" = "true" ]; then \
		FILES+=(-f docker/compose.monitoring.yaml); \
	fi; \
	docker compose --env-file $(ENV_FILE) "$${FILES[@]}" config > $(COMPOSE_FILE) && \
	echo "Rendered $(COMPOSE_FILE) (arch=$${TARGET_ARCH:-amd64} ram=$${RAM_PROFILE:-8g} tls=$${TLS_MODE:-http01} extdb=$${USE_EXTERNAL_DB:-false})"

compose-check: ## Validate rendered compose YAML syntax
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) config --quiet && \
	echo "Compose config valid."

pull: render-compose ## Pull pinned image (uses GHCR token if set)
	@set -a && source $(ENV_FILE) && set +a && \
	if [ -n "$$GHCR_READ_TOKEN" ] && [ -n "$$GHCR_USERNAME" ]; then \
		printf '%s' "$$GHCR_READ_TOKEN" | docker login ghcr.io -u "$$GHCR_USERNAME" --password-stdin; \
	fi && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) pull

up: render-compose compose-check ## Start/update stack respecting PULL_POLICY
	@set -a && source $(ENV_FILE) && set +a && \
	if [ "$${PULL_POLICY:-missing}" = "always" ]; then $(MAKE) pull; fi && \
	PROFILE_ARG=""; \
	if [ "$${ENABLE_MONITORING:-false}" = "true" ]; then PROFILE_ARG="--profile monitoring"; fi && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) $$PROFILE_ARG up -d --remove-orphans

down: ## Stop stack (preserves named volumes & database)
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) down

restart: ## Restart app containers only
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) restart backend frontend websocket queue-short queue-long scheduler

new-site: ## Create site & install INSTALL_APPS (passwords passed via container env)
	@set -a && source $(ENV_FILE) && set +a && \
	export MARIADB_ROOT_PW="$$MARIADB_ROOT_PASSWORD" SITE_ADMIN_PW="$$ADMIN_PASSWORD" && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec -T \
		-e MARIADB_ROOT_PW -e SITE_ADMIN_PW backend \
		bash -euo pipefail -c "bench new-site '$$SITE_NAME' --mariadb-root-password \"\$$MARIADB_ROOT_PW\" --admin-password \"\$$SITE_ADMIN_PW\" --mariadb-user-host-login-scope='%' --set-default" && \
	$(MAKE) install-apps && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec -T backend \
		bench --site "$$SITE_NAME" enable-scheduler

install-apps: ## Install every app listed in INSTALL_APPS (idempotent)
	@set -a && source $(ENV_FILE) && set +a && \
	for app in $$INSTALL_APPS; do \
		echo ">>> Installing $$app on $$SITE_NAME..."; \
		docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec -T backend \
			bash -c "bench --site '$$SITE_NAME' list-apps | grep -qx '$$app' || bench --site '$$SITE_NAME' install-app '$$app'"; \
	done && \
	$(MAKE) migrate

migrate: ## Run DB migrations & clear cache
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec -T backend \
		bench --site "$$SITE_NAME" migrate && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec -T backend \
		bench --site "$$SITE_NAME" clear-cache

test-app: ## Run bench tests: make test-app APP=optima_zatca
	@test -n "$(APP)" || (echo "Usage: make test-app APP=optima_zatca" && exit 1)
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec -T backend \
		bench --site "$$SITE_NAME" run-tests --app "$(APP)"

backup-db: ## Run encrypted DB-only backup
	chmod +x scripts/backup-to-s3.sh && ./scripts/backup-to-s3.sh db

backup-full: ## Run encrypted full backup (DB + files + site_config.json)
	chmod +x scripts/backup-to-s3.sh && ./scripts/backup-to-s3.sh full

restore: ## Restore backup: make restore FILE=/path/to/backup.tar.gz.gpg
	@test -n "$(FILE)" || (echo "Usage: make restore FILE=/path/to/backup.tar.gz.gpg" && exit 1)
	chmod +x scripts/restore-from-s3.sh && ./scripts/restore-from-s3.sh "$(FILE)"

rollback: ## App-only rollback: make rollback TAG=v16-<old-sha>
	@test -n "$(TAG)" || (echo "Usage: make rollback TAG=v16-<old-sha>" && exit 1)
	./scripts/deploy-safe.sh "$(TAG)"

health: ## Run disk/inode/HTTPS/TLS health check
	chmod +x scripts/check-health.sh && ./scripts/check-health.sh

add-cron: ## Install backup + health cron jobs with safe PATH & flock
	@(echo "SHELL=/bin/bash"; \
	  echo "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"; \
	  crontab -l 2>/dev/null | grep -vE '^(SHELL=|PATH=)|backup-to-s3\.sh|check-health\.sh'; \
	  echo "15 * * * * cd $(CURDIR) && ./scripts/backup-to-s3.sh db >> /var/log/erpnext/backup.log 2>&1"; \
	  echo "30 2 * * * cd $(CURDIR) && ./scripts/backup-to-s3.sh full >> /var/log/erpnext/backup.log 2>&1"; \
	  echo "*/15 * * * * cd $(CURDIR) && ./scripts/check-health.sh >> /var/log/erpnext/health.log 2>&1") | crontab -
	@echo "Cron jobs installed."

ssl-check: ## Check live TLS certificate expiry
	@set -a && source $(ENV_FILE) && set +a && \
	echo | openssl s_client -servername "$$SITE_NAME" -connect "$$SITE_NAME:443" 2>/dev/null | openssl x509 -noout -dates -issuer -subject

logs: ## Tail logs (override with SVC=backend or SVC=proxy)
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) logs -f --tail=100 $(SVC)

shell: ## Open interactive bash shell inside backend container
	@set -a && source $(ENV_FILE) && set +a && \
	docker compose -p "$${PROJECT:-erpnext-prod}" -f $(COMPOSE_FILE) exec backend bash
