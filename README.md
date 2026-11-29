# ManageEAT

Management dashboard for restaurant managers. It analyses the data that a restaurant's existing systems already record (orders taken on the waiters' devices and staff clock-ins) but rarely process, and turns it into figures that guide decisions in two areas:

- **Sales**: menu and recipes (cost, markup and food cost of every dish), menu engineering (stars, plowhorses, puzzles, dogs), inventory and reorder alerts, suppliers and deliveries, fixed expenses, profit and loss.
- **Personnel**: restaurant accounts and their managers, roles, employees and clock-ins, customer demand per day and hour, recommended vs. actual staff per role, hours worked and payroll.

Collecting orders and clock-ins is out of scope. On first startup each service loads one month of reproducible demo data (September 2026) into the demo restaurant.

**Live:** https://liglesiasieu2024ui.z1.web.core.windows.net. Log in with the demo account `demo@manageeat.com` / `demo1234`, or register a new restaurant. The first request after a quiet period can take up to a minute while Azure starts the containers and resumes the databases; the UI shows a "starting up" notice and retries.

## Architecture

Assignment 1 built a modular monolith. Assignment 2 split it along the seam of ADR-2 into two services, each with its own container and its own database, and a static UI that calls both from the browser.

```
            browser: static UI (ui/)
             |                    |
             v                    v
   personnel service  <------>  sales service
   (FastAPI, :8000)     HTTP    (FastAPI, :8000)
             |                    |
             v                    v
   personnel database        sales database
```

| Part | Owns | Calls the other service |
|---|---|---|
| `services/personnel` | restaurants and managers (login, tokens), roles, employees, clock-ins, payroll, schedule | `GET /sales/covers` for the diners per hour behind the schedule |
| `services/sales` | menu, recipes, ingredients, suppliers, deliveries, stock, fixed expenses, orders, profit and loss | `GET /personnel/labor-cost` for the wage cost in profit and loss |
| `ui/` | static HTML, CSS and JavaScript; `config.js` holds the two services' URLs | both services, from the browser |

- **Login:** personnel signs short-lived tokens with `TOKEN_SECRET`; sales checks them with the same secret, so it never calls personnel to authenticate a request (ADR-6).
- **Partial failure:** every call across the seam has a 5 s timeout. When the other service is down, the caller answers with the last figures it received and their date (`"source": "snapshot"`), or marks them unavailable (`"source": "unavailable"`); its own domain keeps working (ADR-6).
- **Health:** `GET /health` on each service writes to and reads from its own database and returns `200 {"status": "ok", "db": "ok", "version": "<git sha>"}`, or `503`. It does not depend on the other service.
- **Logs:** one line per request on stdout with method, path, status and duration.
- **Migrations:** numbered T-SQL files in `services/<name>/migrations/`, applied in order on startup and recorded in `schema_migrations`, so each runs exactly once (ADR-7).

The machine-readable description is `system.yaml` (validated against `system.schema.json`) and one `openapi.yaml` per service.

## Run locally with Docker Compose

Requires Docker Desktop. On Apple Silicon, enable "Use Rosetta for x86_64/amd64 emulation" in Docker Desktop, because SQL Server only ships an Intel image.

```bash
git clone https://github.com/liglesias1/ManageEAT.git
cd ManageEAT
cp .env.example .env
```

Fill in the four values in `.env` (it is in `.gitignore` and must never be committed), then:

```bash
docker compose up --build
```

| What | URL |
|---|---|
| UI | http://localhost:8080 |
| personnel service, API docs | http://localhost:8001/docs |
| sales service, API docs | http://localhost:8002/docs |
| health | http://localhost:8001/health, http://localhost:8002/health |

Compose starts SQL Server, runs `db/init.sql` once (one database and one login per service, idempotent), then the two services and an nginx container that serves `ui/` as it is. The data survives `docker compose down`; `docker compose down -v` deletes it.

To see partial failure, stop one service and reload the UI: `docker compose stop sales`, then `docker compose start sales`.

## Run a single service

With Compose, start one service and the database it needs:

```bash
docker compose up --build personnel
```

Without Docker for the service itself (Python 3.10 or higher, which Starlette 1.3.1 requires; the images and CI use 3.12), start only the database with `docker compose up -d sqlserver db-init`, then:

```bash
cd services/personnel
python -m venv venv
source venv/bin/activate
pip install -r requirements.txt -c constraints.txt
export DATABASE_URL="mssql://personnel_app:<PERSONNEL_DB_PASSWORD from .env>@localhost:1433/personnel"
export TOKEN_SECRET="<TOKEN_SECRET from .env>"
python app.py
```

The service listens on `PORT` (default 8000). Sales is the same from `services/sales`, with `sales_app` and the `sales` database. Every variable each service reads, with its default, is listed in `system.yaml`. `DATABASE_URL` and `TOKEN_SECRET` have no default: the service refuses to start without them.

## Tests and coverage

**Unit tests, per service**, against a throwaway database on the local SQL Server (`docker compose up -d sqlserver`; the tests read `MSSQL_SA_PASSWORD` from `.env`, or take an administrator URL from `TEST_SQLSERVER_URL`):

```bash
cd services/personnel
pip install -r requirements-dev.txt -c constraints.txt
python -m pytest --cov=domain --cov=accounts --cov-report=term-missing --cov-fail-under=70
```

```bash
cd services/sales
pip install -r requirements-dev.txt -c constraints.txt
python -m pytest --cov=domain --cov=auth --cov-report=term-missing --cov-fail-under=70
```

Coverage is measured on each service's core logic (its `domain` package, plus `accounts` in personnel and `auth` in sales), and CI fails below 70%. Result on the run that deployed migration 003 ([CD #4](https://github.com/liglesias1/ManageEAT/actions/runs/46247085788)):

| Suite | Tests | Coverage of the core logic |
|---|---|---|
| personnel unit tests | 193 | **99%** (628 of 630 statements) |
| sales unit tests | 201 | **99%** (691 of 693 statements) |
| integration tests across the seam | 9 | (against the running stack) |
| system description tests | 13 | |

The 2 statements left in each service open the real HTTP client to the other service (`sales_client`, `personnel_client`): the unit tests replace it with a stub, and the integration tests run it for real (ADR-9).

**Integration tests across the seam**, against the running Compose stack, from the repository root. With `CAN_STOP_SERVICES=1` they also stop each service in turn and check what the other one answers:

```bash
pip install -r tests/integration/requirements.txt
PERSONNEL_URL=http://localhost:8001 SALES_URL=http://localhost:8002 CAN_STOP_SERVICES=1 python -m pytest tests/integration -v
```

**System description tests**: `system.yaml` against the schema, each `openapi.yaml` against the OpenAPI specification, and both against the code:

```bash
pip install -r tests/system/requirements.txt
pipx run --spec check-jsonschema==0.39.0 check-jsonschema --schemafile system.schema.json system.yaml
openapi-spec-validator services/personnel/openapi.yaml services/sales/openapi.yaml
python -m pytest tests/system -v
```

## CI/CD

`.github/workflows/ci.yml` runs on every push to a branch other than `main` and on every pull request: ruff, each service's unit tests with the 70% gate, the system description checks, the security checks, a build of both images, and the integration tests against the Compose stack.

The security job runs for each service:

- **SAST** with `bandit` over the service's code (tests excluded). A finding of medium or higher severity and confidence fails the pipeline; low-severity findings are listed in the job summary. The only medium finding, the deliberate bind to `0.0.0.0` inside the container, is marked `# nosec B104` with its reason in `config.py`.
- **SCA** with `pip-audit` over every pinned dependency in `constraints.txt`, direct and indirect, which is exactly what the image installs. Any known vulnerability fails the pipeline. Its first run found five advisories in `starlette 0.52.1` ([failed run](https://github.com/liglesias1/ManageEAT/actions/runs/46199351629)); upgrading to `starlette 1.3.1` and `fastapi 0.133.1` fixed them ([fixed run](https://github.com/liglesias1/ManageEAT/actions/runs/46199915103)).

CI never connects to Azure: every database it uses is a SQL Server container with a random password generated in the job. Changes reach `main` only through pull requests whose checks pass.

`.github/workflows/cd.yml` runs on every push to `main`, that is, on every merged pull request, in three jobs that each start only if the previous one passed:

1. **ci** calls the whole CI workflow on the same commit, so nothing is deployed unless it passes.
2. **publish** builds both images and pushes them to GitHub Container Registry as `ghcr.io/liglesias1/manageeat-<service>:<commit SHA>`, built with `provenance: false` so Container Apps can pull them. The packages are public, so Azure pulls them without registry credentials.
3. **deploy** signs in to Azure as the managed identity `liglesias-ieu2024-github` through OpenID Connect (no Azure password is stored), writes the Container Apps secrets again from the GitHub secrets, points each Container App at the new image with all its environment variables, and waits up to 10 minutes until both `/health` answer `200` with this commit as their `version`. A cold start includes resuming a paused database, so the wait is long. Only then does it write `ui/config.js` with the two services' URLs and upload `ui/` to the `$web` container. If a service never becomes healthy, the run fails with the container's last log lines and the UI is left as it was.

The GitHub secrets are the source of truth for every secret: to rotate a password, change it in the database and in GitHub, then re-run the CD workflow.

## Azure deployment

The system runs in my Azure for Students subscription, in the resource group `rg-liglesias-ieu2024`. The resources were created once by hand with the Azure CLI (26 and 28 November 2026); after that, only the pipeline changes anything.

| Resource | Name | Region |
|---|---|---|
| Storage account, static website (the UI) | `liglesiasieu2024ui` | germanywestcentral |
| Container Apps environment | `liglesias-ieu2024-env` | germanywestcentral |
| Log Analytics workspace (created and named by Azure with the environment, so it does not carry the prefix; keeps the containers' logs) | `workspace-rgliglesiasieu20249IfX` | germanywestcentral |
| Container App | `liglesias-ieu2024-personnel` | germanywestcentral |
| Container App | `liglesias-ieu2024-sales` | germanywestcentral |
| User-assigned managed identity for the pipeline | `liglesias-ieu2024-github` | germanywestcentral |
| SQL logical server | `liglesias-ieu2024-sql` | denmarkeast |
| Serverless SQL database | `liglesias-ieu2024-personnel-db` | denmarkeast |
| Serverless SQL database | `liglesias-ieu2024-sales-db` | denmarkeast |

| Live | URL |
|---|---|
| UI (public URL of the system) | https://liglesiasieu2024ui.z1.web.core.windows.net |
| personnel service | https://liglesias-ieu2024-personnel.icybeach-3a2a3488.germanywestcentral.azurecontainerapps.io |
| sales service | https://liglesias-ieu2024-sales.icybeach-3a2a3488.germanywestcentral.azurecontainerapps.io |

### Region and database decisions

The setup guide asks for one region from the subscription's list for everything, and for both databases on Azure SQL's free offer. Neither was possible in this subscription. Every alternative was tried before deviating, and each decision below comes from the error Azure returned.

**1. The subscription allows five regions.** From the policy "Allowed resource deployment regions":

```
$ az policy assignment list --query "[?displayName=='Allowed resource deployment regions'].parameters" -o json
"listOfAllowedLocations": { "value": [ "denmarkeast", "belgiumcentral", "germanywestcentral", "switzerlandnorth", "spaincentral" ] }
```

`germanywestcentral` was chosen for everything, as the most established region on the list, with Container Apps available.

**2. SQL servers are restricted in germanywestcentral and switzerlandnorth.** Creating the server there failed:

```
(RegionDoesNotAllowProvisioning) Location 'Germany West Central' is not accepting creation of new Windows Azure SQL Database servers at this time.
(RegionDoesNotAllowProvisioning) Location 'Switzerland North' is not accepting creation of new Windows Azure SQL Database servers at this time.
```

Instead of trying the remaining regions blindly, I asked the SQL resource provider which regions accept new servers for this subscription:

```
$ az rest --method get --url "https://management.azure.com/subscriptions/$SUB_ID/providers/Microsoft.Sql/locations/$loc/capabilities?api-version=2021-11-01" --query "[status, reason]" -o tsv
belgiumcentral: Available None
denmarkeast: Available None
spaincentral: Available None
germanywestcentral: Visible Provisioning is restricted in this region. Please choose a different region. ...
switzerlandnorth: Visible Provisioning is restricted in this region. Please choose a different region. ...
```

**3. A failed create blocks the server name.** After a failed create, the next attempt in another region failed although no server existed:

```
(InvalidResourceLocation) The resource 'liglesias-ieu2024-sql' already exists in location 'switzerlandnorth' in resource group 'rg-liglesias-ieu2024'. A resource with the same name cannot be created in location 'belgiumcentral'.
$ az resource show --ids ".../resourceGroups/rg-liglesias-ieu2024/providers/Microsoft.Sql/servers/liglesias-ieu2024-sql"
(ResourceNotFound) The Resource 'Microsoft.Sql/servers/liglesias-ieu2024-sql' under resource group 'rg-liglesias-ieu2024' was not found.
```

Retrying once a minute for ten minutes, and `az sql server delete`, did not release it. Deleting and recreating the resource group did, and kept the name the contract requires (`<prefix>-sql`) instead of renaming the server. At that point the group only held the empty UI storage account and the Container Apps environment, which were recreated afterwards with the same names.

**4. The free offer is not available in any region left.** On a server in belgiumcentral, and then on one in denmarkeast, the free-offer database was refused:

```
$ az sql db create ... --edition GeneralPurpose --compute-model Serverless --family Gen5 --min-capacity 0.5 --capacity 1 --backup-storage-redundancy Local --use-free-limit true --free-limit-exhaustion-behavior AutoPause
(ProvisioningDisabled) Provisioning of free limit database is not supported for provided service level objective or region
```

According to the setup guide, spaincentral, the last region on the list, does not have the free offer either.

**5. Decision: serverless databases paid from the student credit, in denmarkeast.** Both databases keep every setting the assignment asks for (General Purpose, serverless, Gen5, 0.5 to 1 vCore, locally redundant backups) without the free offer, as the setup guide does for the group project:

| Setting | Free offer (guide) | Used here | Why |
|---|---|---|---|
| Auto-pause | fixed at 60 min | 60 min | 15 min was refused: `The service level objective 'SQLDB_GP_S_Gen5_1' does not support auto pause delay value '15'` |
| Maximum size | fixed at 32 GB | 2 GB | Storage is billed on the size configured; the demo data needs far less |
| Cost | free | per use, from the student credit | Compute is billed per second only while the database is resumed; while paused, only the 2 GB of storage is billed |

They are still pay-per-use resources (A2 §7.6), and when the credit runs out the subscription stops instead of charging. ADR-8 records this decision.

**6. The SQL server is in a different region from the rest.** The setup guide allows it ("the server can be in a different region from the rest"). Both regions are in the EU, and the extra latency between Frankfurt and Copenhagen is a few milliseconds per query, small next to a cold start.

### Initial Azure setup

Run once, in **bash** (in zsh, `"repo:$GH_REPO:ref:…"` silently loses characters because zsh reads `:r` as a modifier). Requires the Azure CLI, the GitHub CLI (`gh auth login`) and Docker (for `sqlcmd`). On a Mac: `brew install azure-cli gh`.

No password appears here or in any file of the repository. They are generated locally with `openssl`, kept in shell variables and in the macOS Keychain, and stored as GitHub Actions secrets.

**1. Subscription and names**

```bash
az login
az account list --all --refresh -o table
az account set --subscription "<Azure for Students subscription ID>"
az policy assignment list --query "[?displayName=='Allowed resource deployment regions'].parameters" -o json

PREFIX=liglesias-ieu2024
RG=rg-liglesias-ieu2024
LOCATION=germanywestcentral
SQL_LOCATION=denmarkeast
UI_STORAGE=liglesiasieu2024ui
SQL_SERVER="$PREFIX-sql"
SQL_HOST="$SQL_SERVER.database.windows.net"
GH_REPO=liglesias1/ManageEAT
SUB_ID="$(az account show --query id -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"
```

**2. Providers and resource group**

```bash
for p in Microsoft.App Microsoft.OperationalInsights Microsoft.Sql Microsoft.Storage Microsoft.ManagedIdentity; do az provider register --namespace "$p" --wait; done
az group create --name "$RG" --location "$LOCATION"
```

**3. Passwords, generated locally and kept in the Keychain**

```bash
ADMIN_PASS="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | cut -c1-32)Q7z"
PERSONNEL_DB_PASS="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | cut -c1-32)Q7z"
SALES_DB_PASS="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9' | cut -c1-32)Q7z"
TOKEN_SECRET="$(openssl rand -base64 64 | tr -dc 'A-Za-z0-9' | cut -c1-64)"
security add-generic-password -U -a sqladmin -s "$PREFIX-sql-admin" -w "$ADMIN_PASS"
security add-generic-password -U -a personnel_app -s "$PREFIX-personnel-db" -w "$PERSONNEL_DB_PASS"
security add-generic-password -U -a sales_app -s "$PREFIX-sales-db" -w "$SALES_DB_PASS"
security add-generic-password -U -a token -s "$PREFIX-token-secret" -w "$TOKEN_SECRET"
```

They are letters and digits only, so they need no escaping inside `DATABASE_URL`; the `Q7z` suffix guarantees the upper case, lower case and digit that Azure SQL requires.

**4. SQL server and the two serverless databases**

```bash
az sql server create --name "$SQL_SERVER" --resource-group "$RG" --location "$SQL_LOCATION" --admin-user sqladmin --admin-password "$ADMIN_PASS" --minimal-tls-version 1.2
az sql server firewall-rule create --resource-group "$RG" --server "$SQL_SERVER" --name AllowAllAzureServices --start-ip-address 0.0.0.0 --end-ip-address 0.0.0.0
az sql db create --resource-group "$RG" --server "$SQL_SERVER" --name "$PREFIX-personnel-db" --edition GeneralPurpose --compute-model Serverless --family Gen5 --min-capacity 0.5 --capacity 1 --backup-storage-redundancy Local --auto-pause-delay 60 --max-size 2GB
az sql db create --resource-group "$RG" --server "$SQL_SERVER" --name "$PREFIX-sales-db" --edition GeneralPurpose --compute-model Serverless --family Gen5 --min-capacity 0.5 --capacity 1 --backup-storage-redundancy Local --auto-pause-delay 60 --max-size 2GB
```

**5. One contained user per database**, created with `sqlcmd` from the SQL Server image, with the firewall open to my IP only while it runs. A contained user exists only inside its own database, so it cannot even log in to the other one. `db_ddladmin` lets the service run its migrations.

```bash
MYIP="$(curl -s https://api.ipify.org)"
az sql server firewall-rule create --resource-group "$RG" --server "$SQL_SERVER" --name lara-setup --start-ip-address "$MYIP" --end-ip-address "$MYIP"
SQLCMD_IMG=mcr.microsoft.com/mssql/server:2022-latest

docker run --rm --platform linux/amd64 -e SQLCMDPASSWORD="$ADMIN_PASS" "$SQLCMD_IMG" /opt/mssql-tools18/bin/sqlcmd -S "$SQL_HOST" -d "$PREFIX-personnel-db" -U sqladmin -N -l 60 -Q "IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = 'personnel_app') CREATE USER personnel_app WITH PASSWORD = '$PERSONNEL_DB_PASS'; ALTER ROLE db_ddladmin ADD MEMBER personnel_app; ALTER ROLE db_datareader ADD MEMBER personnel_app; ALTER ROLE db_datawriter ADD MEMBER personnel_app;"
docker run --rm --platform linux/amd64 -e SQLCMDPASSWORD="$ADMIN_PASS" "$SQLCMD_IMG" /opt/mssql-tools18/bin/sqlcmd -S "$SQL_HOST" -d "$PREFIX-sales-db" -U sqladmin -N -l 60 -Q "IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = 'sales_app') CREATE USER sales_app WITH PASSWORD = '$SALES_DB_PASS'; ALTER ROLE db_ddladmin ADD MEMBER sales_app; ALTER ROLE db_datareader ADD MEMBER sales_app; ALTER ROLE db_datawriter ADD MEMBER sales_app;"

docker run --rm --platform linux/amd64 -e SQLCMDPASSWORD="$SALES_DB_PASS" "$SQLCMD_IMG" /opt/mssql-tools18/bin/sqlcmd -S "$SQL_HOST" -d "$PREFIX-personnel-db" -U sales_app -N -l 60 -Q "SELECT 1;"

az sql server firewall-rule delete --resource-group "$RG" --server "$SQL_SERVER" --name lara-setup
```

The third command checks the isolation and must fail. It did:

```
Sqlcmd: Error: Microsoft ODBC Driver 18 for SQL Server : Login failed for user 'sales_app'..
```

**6. The UI: a Storage static website**

```bash
az storage account create --name "$UI_STORAGE" --resource-group "$RG" --location "$LOCATION" --kind StorageV2 --sku Standard_LRS --min-tls-version TLS1_2 --allow-blob-public-access false
az storage blob service-properties update --account-name "$UI_STORAGE" --static-website --index-document index.html
UI_ORIGIN="$(az storage account show --name "$UI_STORAGE" --resource-group "$RG" --query primaryEndpoints.web -o tsv)"
UI_ORIGIN="${UI_ORIGIN%/}"
```

`--allow-blob-public-access false` does not affect the static website, which is always public; it only stops any other container from being made public by mistake. `UI_ORIGIN` is the only origin the services accept (CORS).

**7. Container Apps environment and the two apps**

```bash
az containerapp env create --name "$PREFIX-env" --resource-group "$RG" --location "$LOCATION" --logs-destination log-analytics
ENV_DOMAIN="$(az containerapp env show --name "$PREFIX-env" --resource-group "$RG" --query properties.defaultDomain -o tsv)"
PERSONNEL_URL="https://$PREFIX-personnel.$ENV_DOMAIN"
SALES_URL="https://$PREFIX-sales.$ENV_DOMAIN"
PERSONNEL_DB_URL="mssql://personnel_app:$PERSONNEL_DB_PASS@$SQL_HOST:1433/$PREFIX-personnel-db"
SALES_DB_URL="mssql://sales_app:$SALES_DB_PASS@$SQL_HOST:1433/$PREFIX-sales-db"

az containerapp create --name "$PREFIX-personnel" --resource-group "$RG" --environment "$PREFIX-env" --image mcr.microsoft.com/k8se/quickstart:latest --ingress external --target-port 8000 --min-replicas 0 --max-replicas 1 --cpu 0.25 --memory 0.5Gi --secrets "database-url=$PERSONNEL_DB_URL" "token-secret=$TOKEN_SECRET" --env-vars "DATABASE_URL=secretref:database-url" "TOKEN_SECRET=secretref:token-secret" "SALES_URL=$SALES_URL" "CORS_ORIGINS=$UI_ORIGIN"
az containerapp create --name "$PREFIX-sales" --resource-group "$RG" --environment "$PREFIX-env" --image mcr.microsoft.com/k8se/quickstart:latest --ingress external --target-port 8000 --min-replicas 0 --max-replicas 1 --cpu 0.25 --memory 0.5Gi --secrets "database-url=$SALES_DB_URL" "token-secret=$TOKEN_SECRET" --env-vars "DATABASE_URL=secretref:database-url" "TOKEN_SECRET=secretref:token-secret" "PERSONNEL_URL=$PERSONNEL_URL" "CORS_ORIGINS=$UI_ORIGIN"
```

Each app scales between 0 and 1 replicas, so nothing runs while it is idle and migrations at startup never run twice at once. The connection string and the token secret are Container Apps secrets, read through `secretref:`; the other service's URL and the CORS origin are plain variables. The ingress CORS setting is left off, because it rejects the browser's preflight for JSON requests; CORS is handled in each service, from `CORS_ORIGINS`. The placeholder image is replaced by the first deployment.

**8. The pipeline's identity, signed in through OpenID Connect**

```bash
az identity create --name "$PREFIX-github" --resource-group "$RG" --location "$LOCATION"
CLIENT_ID="$(az identity show --name "$PREFIX-github" --resource-group "$RG" --query clientId -o tsv)"
PRINCIPAL_ID="$(az identity show --name "$PREFIX-github" --resource-group "$RG" --query principalId -o tsv)"
RG_ID="$(az group show --name "$RG" --query id -o tsv)"
az role assignment create --assignee-object-id "$PRINCIPAL_ID" --assignee-principal-type ServicePrincipal --role Contributor --scope "$RG_ID"

OWNER_ID="$(gh api repos/${GH_REPO} --jq .owner.id)"
REPO_ID="$(gh api repos/${GH_REPO} --jq .id)"
az identity federated-credential create --name github-main --identity-name "$PREFIX-github" --resource-group "$RG" --issuer https://token.actions.githubusercontent.com --subject "repo:${GH_REPO}:ref:refs/heads/main" --audiences api://AzureADTokenExchange
az identity federated-credential create --name github-main-ids --identity-name "$PREFIX-github" --resource-group "$RG" --issuer https://token.actions.githubusercontent.com --subject "repo:liglesias1@${OWNER_ID}/ManageEAT@${REPO_ID}:ref:refs/heads/main" --audiences api://AzureADTokenExchange
```

IE accounts cannot create service principals, so the pipeline signs in as a user-assigned managed identity with Contributor on this resource group only. Azure issues it a token only for runs on `main` of this repository; both subject formats are registered because GitHub may send either. No Azure password is stored anywhere.

**9. GitHub Actions secrets and variables**

```bash
printf '%s' "$CLIENT_ID" | gh secret set AZURE_CLIENT_ID --repo "$GH_REPO"
printf '%s' "$TENANT_ID" | gh secret set AZURE_TENANT_ID --repo "$GH_REPO"
printf '%s' "$SUB_ID" | gh secret set AZURE_SUBSCRIPTION_ID --repo "$GH_REPO"
printf '%s' "$PERSONNEL_DB_PASS" | gh secret set PERSONNEL_DB_PASSWORD --repo "$GH_REPO"
printf '%s' "$SALES_DB_PASS" | gh secret set SALES_DB_PASSWORD --repo "$GH_REPO"
printf '%s' "$TOKEN_SECRET" | gh secret set TOKEN_SECRET --repo "$GH_REPO"
gh variable set PREFIX --repo "$GH_REPO" --body "$PREFIX"
gh variable set RESOURCE_GROUP --repo "$GH_REPO" --body "$RG"
gh variable set UI_STORAGE --repo "$GH_REPO" --body "$UI_STORAGE"
```

The values go to `gh` through standard input, so they never appear in a command line or in the shell history.

**10. Read access for the professors**

```bash
az role assignment create --assignee amartini@faculty.ie.edu --role Reader --scope "$RG_ID"
az role assignment create --assignee bserra@faculty.ie.edu --role Reader --scope "$RG_ID"
```

## Project structure

```
services/personnel/      personnel service: app.py, config.py, database.py, migrations.py, observability.py
  accounts/              restaurants, managers, passwords and tokens
  domain/                roles, employees, clock-ins, demand, schedule and payroll
  migrations/            numbered T-SQL migrations
  tests/                 unit tests against a throwaway SQL Server database
  Dockerfile, requirements.txt, constraints.txt, openapi.yaml
services/sales/          sales service, same layout (auth.py checks the tokens personnel signs)
ui/                      static UI: one HTML page per screen, js/, static/, config.js
db/init.sql              local only: creates both databases and logins (run once by compose)
tests/integration/       tests across the seam, against the running Compose stack
tests/system/            system.yaml and the OpenAPI documents checked against the code
docker-compose.yml       the whole system locally
system.yaml              system description, validated against system.schema.json
.github/workflows/       ci.yml (every push and pull request) and cd.yml (every merge to main)
```

## Documentation

- `ADR.md`: architecture decisions 1 to 5 (Assignment 1) and 6 to 10 (the split, data and migrations, serverless hosting on Azure, pipeline and testing, and the separate authentication service not built)
- `AI_USAGE.md`: how AI was used, row by row, including for the Dockerfiles, the compose file, the workflows and the Azure setup

## AI disclosure

I used Claude (Anthropic) as an assistant throughout this assignment: to discuss design options, draft code, tests, Dockerfiles, the compose file, the CI and CD workflows and the documentation, and to guide the Azure setup. Every decision about the system is mine and is recorded as such in `AI_USAGE.md`, which separates what I decided from what the AI suggested and what I rejected, and explains each file in my own words. I reviewed, ran and tested everything before committing it, checked the deployment on Azure myself, and I can explain every line of the repository.