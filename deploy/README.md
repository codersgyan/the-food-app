# Running it on servers

These are the steps to run the app on three Linux machines, at `https://food-api.sys0.in`. It's the design from the reverse proxy lesson:

- **The proxy machine** runs nginx. It's the only machine with a public address. nginx answers HTTPS on port 443 and passes each request to our API server over the private network.
- **The API machine** runs our API server, on port 8080 of its private address.
- **The database machine** runs Postgres, on port 5432 of its private address.

All three are in one private network (on AWS, a VPC). The API server and Postgres have private addresses only, so nobody on the internet can reach them, and each machine's CPU and memory show one part's load alone. In this guide the API server is at `10.0.2.10` and Postgres at `10.0.2.20`; use your own machines' private addresses.

Our API server and Postgres run in Docker, with `compose.api.yaml` and `compose.db.yaml`. nginx runs on the proxy machine itself, installed with apt, because then certbot can renew its certificate and reload it without any extra setup. The nginx in `compose.yaml` (`make proxy`) is only for trying the proxy on your laptop.

A side project that won't grow can put all three on one machine, as the reverse proxy lesson says. This guide covers the three-machine layout, because it's the one our load tests measure.

We tested these steps on Ubuntu 26.04 LTS, on small AWS ARM machines in Mumbai (`c7g.medium`: 1 vCPU and 2 GB of memory each). They work on Ubuntu 24.04 too. Give the API and database machines a disk of at least 20 GB: the first build takes about 3 GB for Docker's images and its build cache, which fills three quarters of the default 8 GB disk on AWS.

`deploy/setup.sh` runs steps 2 to 5 for you, one machine at a time, once step 1 is done:

```sh
./deploy/setup.sh db                                                    # on the database machine
DB_HOST=10.0.2.20 POSTGRES_PASSWORD=… ./deploy/setup.sh api             # on the API machine
API_HOST=10.0.2.10 DOMAIN=food-api.sys0.in EMAIL=you@example.com ./deploy/setup.sh proxy
```

The `infra/` folder goes one step further, and creates the machines too. The steps below are what both of them do, one command at a time.

## 1. The network, the firewalls and the domain

Cloud servers have a firewall outside the machine. On AWS, it's each instance's security group. Open only what each machine needs:

| Machine | Open to |
| --- | --- |
| proxy | ports 80 (HTTP) and 443 (HTTPS) to everyone: Let's Encrypt checks the domain over 80, and the app is on 443. SSH from your own IP address. |
| API | port 8080 from the proxy only. SSH from the proxy. |
| database | port 5432 from the API machine only. SSH from the proxy. |

You reach the private machines through the proxy, with `ssh -J ubuntu@<proxy's public address> ubuntu@10.0.2.10`. While you set them up, they also need to download Docker and our images, so they need a way out to the internet: on AWS, a NAT gateway, or the proxy machine forwarding their traffic (that's what `infra/` does).

Then add a DNS `A` record for `food-api.sys0.in` with the **proxy's** public address. Check it before going on:

```sh
dig +short food-api.sys0.in
```

## 2. Install Docker and get the code (API and database machines)

Install Docker from Docker's own apt repository. It comes with Compose, and it's newer than Ubuntu's `docker.io` package, which doesn't include Compose. These are the steps from Docker's install guide for Ubuntu (https://docs.docker.com/engine/install/ubuntu/):

```sh
sudo apt update
sudo apt install ca-certificates curl
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
sudo tee /etc/apt/sources.list.d/docker.sources > /dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
sudo apt update
sudo apt install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo docker compose version
```

Then clone the repo on both machines. Every command from now on runs inside this folder:

```sh
git clone https://github.com/codersgyan/the-food-app.git
cd the-food-app
```

## 3. Start Postgres (database machine)

Postgres's settings live in `/etc/food-db.env`, outside the repo, so they never end up in git: a new random password, and the machine's private address, where Postgres listens.

```sh
sudo tee /etc/food-db.env > /dev/null <<EOF
POSTGRES_PASSWORD=$(openssl rand -hex 16)
PRIVATE_IP=10.0.2.20
EOF
sudo chmod 600 /etc/food-db.env
sudo docker compose -f compose.db.yaml --env-file /etc/food-db.env up -d --build --wait
```

`chmod 600` makes the file readable only by root, because it holds the password. Postgres is published on `10.0.2.20:5432`, the private address, and never on a public one. This matters, because ports that Docker publishes skip the ufw firewall, so `"5432:5432"` would open Postgres on every address the machine has. Postgres restarts by itself if it stops, and when the machine reboots.

## 4. Start the API server (API machine)

The API server's settings live in `/etc/food-api.env`: the two secrets, the same Postgres password as on the database machine, where Postgres is, and this machine's private address. Never reuse the values from `.env.example`, because they're in a public repo.

```sh
sudo tee /etc/food-api.env > /dev/null <<EOF
JWT_SECRET=$(openssl rand -hex 32)
PAYMENT_WEBHOOK_SECRET=$(openssl rand -hex 32)
POSTGRES_PASSWORD=<the one in /etc/food-db.env>
DB_HOST=10.0.2.20
PRIVATE_IP=10.0.2.10
EOF
sudo chmod 600 /etc/food-api.env
sudo docker compose -f compose.api.yaml --env-file /etc/food-api.env up -d --build
```

You can add any other setting from `.env.example` to it, like `FAKEPAY_DELAY`. Don't set `ADDR` or `DATABASE_URL`: `compose.api.yaml` sets them for the container. The build leaves about 1.5 GB of cache behind. On a small disk, free it with `sudo docker builder prune -f`.

Then create the tables, and add the sample data. `run --rm` starts a one-off container from the same image, runs the program, and removes the container:

```sh
sudo docker compose -f compose.api.yaml --env-file /etc/food-api.env run --rm api migrate up
sudo docker compose -f compose.api.yaml --env-file /etc/food-api.env run --rm api seed
curl -s 10.0.2.10:8080/v1/restaurants/1/menu
```

## 5. Get a certificate, then start nginx (proxy machine)

HTTPS needs a certificate for `food-api.sys0.in`. We get a free one from Let's Encrypt, using a program called certbot. Before Let's Encrypt gives us one, it checks that we really control the domain: certbot puts a small file on our server, and Let's Encrypt fetches it over plain HTTP. So port 80 has to be open. If the server runs the ufw firewall, open ports 80 and 443:

```sh
sudo ufw allow 'Nginx Full'
```

Install nginx and certbot, and get the certificate:

```sh
sudo apt install nginx certbot python3-certbot-nginx
sudo certbot certonly --nginx -d food-api.sys0.in \
  --deploy-hook "systemctl reload nginx"
```

The first time, certbot asks for an email address, where Let's Encrypt warns you if a certificate is about to expire, and asks you to agree to the Let's Encrypt Subscriber Agreement. It saves the certificate in `/etc/letsencrypt/live/food-api.sys0.in/`, which is where our nginx config looks for it.

Ubuntu's nginx accepts at most 768 connections per worker process. Each request through nginx uses two: one from the client to nginx, and one from nginx to our API server. nginx runs one worker per CPU, so on a 1-CPU machine that's only about 384 clients at once, and after that nginx refuses new connections. So allow 4,096 connections per worker, and let each worker open enough files for them, because every connection is an open file:

```sh
sudo sed -i 's/worker_connections 768;/worker_connections 4096;/' /etc/nginx/nginx.conf
sudo sed -i '/^worker_processes/a worker_rlimit_nofile 8192;' /etc/nginx/nginx.conf
```

Then install our config, with your API server's private address in place of `10.0.2.10` if it's different, and reload nginx:

```sh
sudo cp deploy/nginx/food-api.conf /etc/nginx/sites-available/food-api.sys0.in.conf
sudo ln -s /etc/nginx/sites-available/food-api.sys0.in.conf /etc/nginx/sites-enabled/
sudo nginx -t
sudo systemctl reload nginx
```

### How the certificate renews itself

A Let's Encrypt certificate lasts 90 days. The certbot package installs a timer that runs `certbot renew` twice a day, and it renews any certificate that has less than 30 days left. You can see the timer here:

```sh
systemctl list-timers certbot.timer
```

Renewing writes a new certificate to the disk, but nginx keeps the old one in memory until it's reloaded. That's what `--deploy-hook` is for: after every renewal, certbot runs `systemctl reload nginx`, so nginx picks up the new certificate. certbot saves the hook in `/etc/letsencrypt/renewal/food-api.sys0.in.conf`, so you give it only once. Without it, every renewal would work, and the site would still stop working on the day the old certificate expires.

To check that renewal works, without waiting two months:

```sh
sudo certbot renew --dry-run
```

It goes through the whole renewal against Let's Encrypt's test servers, and changes nothing.

## 6. Check it from your laptop

```sh
curl https://food-api.sys0.in/v1/restaurants/1/menu
curl -sI -H 'Accept-Encoding: gzip' https://food-api.sys0.in/v1/restaurants/1/menu | grep -i content-encoding
```

The first one returns the menu, and the second one shows that nginx compressed it. The API server and Postgres have no public address, so there's nothing else on the internet to try.

## Updating to a new version

On the API machine, get the new code, rebuild the image, and apply any new migrations:

```sh
git pull
sudo docker compose -f compose.api.yaml --env-file /etc/food-api.env up -d --build
sudo docker compose -f compose.api.yaml --env-file /etc/food-api.env run --rm api migrate up
```

The data stays in the `pgdata` volume on the database machine, so rebuilding doesn't touch it. Don't run `seed` again, because it empties every table.
