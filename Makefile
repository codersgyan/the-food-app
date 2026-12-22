# Load the settings from .env, if it exists (cp .env.example .env).
-include .env
export

.PHONY: db db-down migrate migrate-down run seed seed-launch test proxy cloud-up cloud-loadtest cloud-proof cloud-ssh cloud-down

# Start Postgres and wait until it accepts connections.
db:
	docker compose up -d --wait postgres

# Stop Postgres. Your data stays in the pgdata volume.
db-down:
	docker compose down

# Apply every new migration.
migrate:
	go run ./cmd/migrate up

# Roll back the most recent migration.
migrate-down:
	go run ./cmd/migrate down

# Run the API server on :8080.
run:
	go run ./cmd/api

# Empty the database and fill it with sample restaurants, dishes and users.
seed:
	go run ./cmd/seed

# Run every test. Needs Postgres running (make db).
test:
	go test ./...

# The launch numbers from the path, for load tests: 50 restaurants with 40
# dishes each and a staff login for every restaurant, 1,000 customers, and a
# year of orders at 1,000 a day.
seed-launch:
	go run ./cmd/seed -restaurants 50 -dishes 40 -customers 1000 -orders 365000

# Create the four machines on AWS and set them up (see infra/README.md).
cloud-up:
	./infra/up.sh

# Run one load test on them: make cloud-loadtest NAME=dinner-rush STEPS="1"
cloud-loadtest:
	cd loadtest && \
	SSH_CONFIG=$$(terraform -chdir=../infra output -raw ssh_config) \
	BASE_URL=https://$$(terraform -chdir=../infra output -raw domain) \
	./run.sh "$(NAME)" "$(STEPS)"

# The whole proof in one command: create the machines, run every test, save
# the results, and delete the machines (see loadtest/README.md).
cloud-proof:
	./loadtest/proof.sh

# Log in to one of the machines: make cloud-ssh HOST=api (proxy, api, db or runner)
cloud-ssh:
	ssh -F infra/secrets/ssh_config $(HOST)

# Delete everything on AWS, and the DNS record.
cloud-down:
	./infra/down.sh

# Start nginx in front of the API server, on localhost:8000.
proxy:
	docker compose --profile proxy up -d nginx
