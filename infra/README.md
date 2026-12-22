# Machines on AWS, with one command

This folder creates the machines our load tests run on, sets them up, and deletes them again. We use it whenever a lesson needs a real test: create the machines, run the tests, keep the results, and delete everything, so nothing keeps costing money.

It uses Terraform, a tool that creates cloud resources from files that describe them. `main.tf` describes everything, laid out like the reverse proxy lesson:

| Machine | Type (default) | What runs on it |
| --- | --- | --- |
| proxy | `c7g.medium`: 1 ARM vCPU, 2 GB | nginx, with the only public address of our three |
| API | `c7g.medium`: 1 ARM vCPU, 2 GB | our API server, in Docker, private address `10.0.2.10` |
| database | `c7g.medium`: 1 ARM vCPU, 2 GB | Postgres, in Docker, private address `10.0.2.20` |
| test runner | `c7g.2xlarge`: 8 ARM vCPUs, 16 GB | k6, which sends the load to our domain like a real user's device |

The three machines of our design are small on purpose: at launch, our dinner rush is about 7 requests a second. The test runner is far bigger, so the tool that sends the load is never what slows a test down.

It also creates:

- A private network (VPC) with a public side, for the proxy and the test runner, and a private side, for the API server and Postgres.
- A firewall for each machine: SSH only from your IP address (and to the private machines only through the proxy), ports 80 and 443 open on the proxy, 8080 on the API server only for the proxy, and 5432 on Postgres only for the API server.
- A way out to the internet for the private machines, so they can download Docker and our images while we set them up: the proxy machine forwards their traffic. AWS's NAT gateway would do the same, but it bills by the hour and doesn't delete itself with the machines.
- A new SSH key and an SSH config, saved in `infra/secrets/`.
- The DNS record for the domain, on Cloudflare, pointing at the proxy.
- A safety net: each machine shuts itself down and is deleted after 6 hours, in case you forget to delete them.

## What you need

- **Terraform** 1.6 or newer ([install it](https://developer.hashicorp.com/terraform/install)). OpenTofu works too: use `tofu` where it says `terraform`.
- **An AWS account**, with an access key for a user that can manage EC2 (instances, VPCs, subnets, route tables, security groups, key pairs) and read SSM parameters. Terraform reads the key from `~/.aws/credentials`, `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`, or `AWS_PROFILE`.
- **A domain on Cloudflare**, and a Cloudflare API token with two permissions on that zone: Zone → Zone → Read, and Zone → DNS → Edit. Terraform reads it from `CLOUDFLARE_API_TOKEN`.

To use your own domain instead of ours, set these before running anything:

```sh
export TF_VAR_domain=food-api.example.com TF_VAR_cloudflare_zone=example.com
```

To try other machine sizes, set `TF_VAR_proxy_instance_type`, `TF_VAR_api_instance_type` or `TF_VAR_db_instance_type`, like `TF_VAR_api_instance_type=c7g.large`.

If the domain already has an `A` record you made by hand, delete it in Cloudflare first. Terraform makes its own, and two records would send some visitors to the wrong server.

## Use it

From the repo's root folder:

```sh
export CLOUDFLARE_API_TOKEN=…
export EMAIL=you@example.com   # Let's Encrypt writes here about the certificate

make cloud-proof               # everything: create, test, save the results, delete
```

Or one part at a time:

```sh
make cloud-up                                          # about 15 minutes
make cloud-loadtest NAME=dinner-rush STEPS="1"
make cloud-ssh HOST=db                                 # proxy, api, db or runner
make cloud-down                                        # deletes everything
```

`make cloud-up` runs `infra/up.sh`, which:

1. creates everything in `main.tf` with `terraform apply`
2. waits for the four machines to start
3. copies the repo from your laptop to the three machines of our design, as it is now, uncommitted changes included
4. runs `deploy/setup.sh` on each, in order: Postgres, then the API server (seeded with the launch numbers, `SEED=launch`), then nginx and the certificate
5. installs k6 on the test runner

`make cloud-proof` runs `loadtest/proof.sh`, which does all of that, runs every test, and deletes the machines at the end, even if a test fails or you press Ctrl+C. See [loadtest/README.md](../loadtest/README.md).

`make cloud-down` runs `infra/down.sh`, which deletes everything `make cloud-up` created, including the DNS record.

## The certificate

Let's Encrypt gives a domain at most 5 identical certificates a week. So we don't ask for a new one every time: after setting up the proxy, `up.sh` downloads `/etc/letsencrypt` to `infra/secrets/letsencrypt-<domain>.tar.gz`, and the next `make cloud-up` puts it back before certbot runs. certbot sees a valid certificate and keeps it. When the certificate has less than 30 days left, certbot renews it on the proxy, and `down.sh` saves the new one.

That file holds the certificate's private key, so it stays in `infra/secrets/`, which git ignores. Never commit it.

## What it costs

AWS bills these machines by the second, and only while they exist. In Mumbai, on demand, in December 2026: the proxy, the API server and Postgres about $0.025 an hour each, and the test runner about $0.20. That's about $0.27 an hour for all four, so the whole proof, about 4 hours, costs around a dollar and a half, plus a few cents for disks and traffic. `make cloud-down` stops the bill. Check the current prices on the [EC2 pricing page](https://aws.amazon.com/ec2/pricing/on-demand/).

## Files

| File | What it is |
| --- | --- |
| `versions.tf` | the Terraform providers we use, for AWS, Cloudflare and a few helpers |
| `variables.tf` | everything you can change, like the domain, region and machine sizes |
| `main.tf` | the network, machines, firewalls, SSH key and config, and DNS record |
| `outputs.tf` | what the scripts need to know: the addresses and the SSH config |
| `up.sh`, `down.sh` | create and set up, and delete |
| `.terraform.lock.hcl` | the exact provider versions, so everyone gets the same ones |
