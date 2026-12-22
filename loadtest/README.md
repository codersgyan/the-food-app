# Load test

This folder tests the claims the path makes about our app, on real machines: that our design handles the dinner rush, and how much more traffic it takes before it breaks.

It runs on the machines `infra/` creates, in one AWS zone: the proxy (nginx), the API server and Postgres, each on its own machine as in the reverse proxy lesson, and a separate test runner that sends the traffic. The test runner is a different machine, so the tool that sends the load never competes with our app for CPU.

## What a test sends

The traffic follows the launch numbers in the path (`content/course/NUMBERS.md`): 50 restaurants, 1,000 orders a day, and 600 of them in the dinner rush from 8 to 10pm. That's one order every 12 seconds, and it's **1x**. `MULT=2` doubles all the traffic, and so on.

**Customers.** A new customer visit starts at a fixed rate, whether or not the server keeps up, the way real customers keep arriving. In each visit:

1. 1 in 10 visits starts with a login: `POST /v1/login`, then `POST /v1/login/verify`. The others are already logged in.
2. `GET /v1/me`.
3. `GET /v1/restaurants?near=…`, from a random spot in Bengaluru: the first page, the nearest 20 restaurants.
4. Four menus from the nearest restaurants, `GET /v1/restaurants/{id}/menu`.
5. 4 in 10 visits then order: `POST /v1/orders` with one to three dishes, `POST /v1/orders/{id}/pay`, and then `GET /v1/orders/{id}` every second until the payment goes through. The other visits only browse.

Between steps, the customer pauses for half a second to a second and a half, like a person reading the screen. That makes about 20 requests for every order, the number the lessons use, so about 2 requests a second at 1x.

**Restaurant tablets.** Each of the 50 restaurants has a tablet that asks `GET /v1/restaurants/{id}/orders?status=paid` every 10 seconds, so 5 requests a second at 1x. When it finds an order, it accepts it and marks it ready. With more traffic, the tablets grow too, as if the app had more restaurants: at `MULT=10`, each of our 50 tablets asks 10 times every 10 seconds, standing in for 500. `TABLET_MULT=1` keeps them at 50 tablets instead.

Requests ask for gzip, like a phone does, so nginx compresses the responses.

**The data.** The database is seeded with the launch numbers (`SEED=launch`): 50 restaurants with 40 dishes each and a staff login for each, 1,000 customers, and a year of past orders at 1,000 a day, so 365,000 orders and about 730,000 rows in order_items. Each step starts with that year of orders, and none of the orders earlier steps placed.

## The proof, in one command

```sh
export CLOUDFLARE_API_TOKEN=… EMAIL=you@example.com   # and your AWS credentials
make cloud-proof
```

`proof.sh` creates the machines, then runs:

1. **dinner-rush**: 3 minutes at 1x, our real dinner rush.
2. **ceiling**: more traffic, step by step (2x, 5x, 10x, 20x, 50x, …), until a step fails.
3. **ceiling-closer**: between the last step that passed and the first that failed, halving the gap until the two are within 10%.
4. **long-run**: the highest load that passed, for 2 hours, as long as the real dinner rush.

Then it deletes the machines, even if a test fails or you press Ctrl+C. Everything goes into `results/<date>-proof/`, one folder for each test, with `proof.log` and `plan.txt`. It takes about 4 hours. `KEEP=1` leaves the machines running at the end.

## One test at a time

```sh
make cloud-up
make cloud-loadtest NAME=dinner-rush STEPS="1"
make cloud-loadtest NAME=more STEPS="2 5 10 20"
SEARCH=1 make cloud-loadtest NAME=closer STEPS="50 100"
DURATION=2h NOSTOP=1 make cloud-loadtest NAME=long STEPS="60"
make cloud-down
```

Each step lasts 3 minutes (`DURATION`), with 30 seconds of rest between steps (`REST`). A step passes when, for the whole step, menus stay under 1 second at p99 (the requirement from the lessons), under 1% of requests fail, under 0.1% of order requests (`POST /v1/orders`) fail (the 99.9% requirement), and k6 drops under 1% of the visits because the server couldn't take them in time. The test stops at the first step that doesn't pass, unless `NOSTOP=1`. Before the first step, a one-minute warm-up at 1x fills the caches, and isn't recorded.

k6 runs in the background on the test runner, so a long run keeps going even if your laptop loses its connection for a while.

## What a test records

`run.sh` writes everything into `results/<date>-<name>/`:

| File | What's in it |
| --- | --- |
| `test.txt` | the test's settings |
| `env-before-proxy.txt`, `env-before-api.txt`, `env-before-db.txt` | each machine: type, versions, settings; nginx's config; the git commit and any uncommitted changes; Postgres's settings, row counts and indexes |
| `env-after-db.txt` | Postgres's row counts after the test |
| `runner.txt` | the test runner's machine and k6 version |
| `steps.csv` | each step: when it ran, in UTC, requests a second, menu p99, failed requests (all, and `POST /v1/orders` alone, for the 99.9% requirement), dropped visits, lines in nginx's error log, and whether it passed |
| `result.env` | the highest multiplier that passed and the lowest that failed |
| `limit.txt` | with `SEARCH=1`, where the limit is |
| `nginx-error.log` | everything nginx wrote to its error log during the test |
| `k6-<n>-<m>x.txt` | each step's results: count, rate, p50, p95, p99, max and failures for every kind of request |
| `k6-<n>-<m>x.json` | everything k6 measured in that step |
| `pg-<n>-<m>x-before.json`, `pg-<n>-<m>x-after.json` | Postgres's own counts around each step: transactions, pages read from memory and from disk, and sequential and index scans for each table |
| `monitor-proxy.csv`, `monitor-api.csv`, `monitor-db.csv` | every 5 seconds on each machine: CPU in cores for the machine and for nginx, the API server or Postgres, memory, network traffic, and open connections to its port |
| `monitor-runner.csv` | the same for the test runner, to show it wasn't the bottleneck |

The `login` and `verify` times include the fake OTP service's delay of 200 to 500 ms, on purpose. So read the row for each kind of request, not only the `ALL` row.

The first test logs in all 1,000 customers and the 50 tablets once, with `prepare.js`, and keeps their tokens on the test runner.
