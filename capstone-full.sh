#!/usr/bin/env bash
# =====================================================================
# capstone-full.sh - Azure capstone, everything in one file
# Run with:  bash capstone-full.sh
# It asks for passwords. Nothing secret is stored in this file.
# =====================================================================

RG="rg-capstone-project"
LOC="${LOC:-eastasia}"
APP="capstone"
SUF="${SUF:-46082}"

VNET="vnet-${APP}"
GW="appgw-${APP}"
PIP="pip-appgateway"
ACR="acr${APP}${SUF}"
PG="postgres-${APP}-${SUF}"
KV="kv-${APP}-${SUF}"
WS="law-${APP}"
AI="appi-${APP}"
IDN="id-${APP}"
AG="ag-${APP}"
RSV="rsv-${APP}"

FRONT_CIDR="10.0.1.0/24"
BACK_CIDR="10.0.2.0/24"
DB_CIDR="10.0.3.0/24"
GW_CIDR="10.0.4.0/24"

ALERT_EMAIL="${ALERT_EMAIL:-}"
TAGS="Environment=Production Project=Capstone Owner=Student Compliance=Required CostCenter=Training DataClass=Internal"

DOCS="$HOME/capstone-docs"
CERTS="$HOME/capstone-certs"
BK="$HOME/capstone-backups"
mkdir -p "$DOCS" "$CERTS" "$BK"
chmod 700 "$CERTS" "$BK"
ERRF="$(mktemp)"
trap 'rm -f "$ERRF"' EXIT

if [ -z "$DB_PASS" ]; then read -rsp "DB password: " DB_PASS; echo; fi
if [ -z "$CERT_PASS" ]; then read -rsp "Cert password: " CERT_PASS; echo; fi
if [ -z "$DB_PASS" ] || [ -z "$CERT_PASS" ]; then
  echo "Both passwords are required"
  exit 1
fi

step() { echo ""; echo "=== $1 ==="; }

exists() { "$@" >/dev/null 2>&1; }

try() {
  desc="$1"; shift
  if "$@" >/dev/null 2>"$ERRF"; then
    echo "ok: $desc"
    return 0
  fi
  echo "WARN: $desc failed"
  head -n 3 "$ERRF"
  return 1
}

retry() {
  n="$1"; d="$2"; shift 2
  i=1
  while [ "$i" -le "$n" ]; do
    if "$@" >/dev/null 2>"$ERRF"; then
      echo "ok: $1 $2 $3"
      return 0
    fi
    sleep "$d"
    i=$((i+1))
  done
  echo "WARN: gave up after $n tries: $1 $2 $3"
  head -n 3 "$ERRF"
  return 1
}

# ---------------------------------------------------------------------
step "0. Setup and login"
az config set extension.use_dynamic_install=yes_without_prompt extension.dynamic_install_allow_preview=true >/dev/null 2>&1
exists az account show || az login --use-device-code
az account show --query "{subscription:name,user:user.name}" -o table
if [ -z "$ALERT_EMAIL" ]; then
  ALERT_EMAIL="$(az account show --query user.name -o tsv 2>/dev/null)"
fi

# ---------------------------------------------------------------------
step "1. Register Azure services (providers)"
PROVIDERS="Microsoft.Network Microsoft.Compute Microsoft.Storage Microsoft.ContainerRegistry Microsoft.ContainerInstance Microsoft.DBforPostgreSQL Microsoft.KeyVault Microsoft.OperationalInsights Microsoft.Insights Microsoft.ManagedIdentity Microsoft.RecoveryServices Microsoft.AlertsManagement Microsoft.Portal"
for P in $PROVIDERS; do
  az provider register --namespace "$P" >/dev/null 2>&1
done
for P in $PROVIDERS; do
  echo "waiting for $P"
  az provider register --namespace "$P" --wait >/dev/null 2>&1
done

# ---------------------------------------------------------------------
step "2. Resource group"
exists az group show -n "$RG" || try "create resource group" az group create -n "$RG" -l "$LOC" --tags $TAGS

# ---------------------------------------------------------------------
step "3. Network: NSGs, rules, VNet, subnets"
for N in nsg-frontend nsg-backend nsg-database; do
  exists az network nsg show -g "$RG" -n "$N" || try "create $N" az network nsg create -g "$RG" -n "$N" -l "$LOC"
done
try "rule AllowHTTP" az network nsg rule create -g "$RG" --nsg-name nsg-frontend -n AllowHTTP --protocol tcp --priority 1000 --destination-port-range 80 --access allow
try "rule AllowHTTPS" az network nsg rule create -g "$RG" --nsg-name nsg-frontend -n AllowHTTPS --protocol tcp --priority 1001 --destination-port-range 443 --access allow
try "rule AllowFromFrontend (8080)" az network nsg rule create -g "$RG" --nsg-name nsg-backend -n AllowFromFrontend --protocol tcp --priority 1000 --source-address-prefixes "$FRONT_CIDR" --destination-port-range 8080 --access allow
try "rule AllowFromBackend (5432)" az network nsg rule create -g "$RG" --nsg-name nsg-database -n AllowFromBackend --protocol tcp --priority 1000 --source-address-prefixes "$BACK_CIDR" --destination-port-range 5432 --access allow

exists az network vnet show -g "$RG" -n "$VNET" || try "create vnet" az network vnet create -g "$RG" -n "$VNET" -l "$LOC" --address-prefixes 10.0.0.0/16

mk_subnet() {
  exists az network vnet subnet show -g "$RG" --vnet-name "$VNET" -n "$1" && { echo "ok: subnet $1 exists"; return 0; }
  if [ -n "$3" ]; then
    try "subnet $1" az network vnet subnet create -g "$RG" --vnet-name "$VNET" -n "$1" --address-prefixes "$2" --network-security-group "$3"
  else
    try "subnet $1" az network vnet subnet create -g "$RG" --vnet-name "$VNET" -n "$1" --address-prefixes "$2"
  fi
}
mk_subnet frontend "$FRONT_CIDR" nsg-frontend
mk_subnet backend "$BACK_CIDR" nsg-backend
mk_subnet database "$DB_CIDR" nsg-database
mk_subnet subnet-appgateway "$GW_CIDR" ""

exists az network public-ip show -g "$RG" -n "$PIP" || try "create public IP" az network public-ip create -g "$RG" -n "$PIP" -l "$LOC" --allocation-method Static --sku Standard

# ---------------------------------------------------------------------
step "4. Monitoring base: Log Analytics and Application Insights"
exists az monitor log-analytics workspace show -g "$RG" -n "$WS" || try "create log analytics workspace" az monitor log-analytics workspace create -g "$RG" -n "$WS" -l "$LOC"
WS_ID="$(az monitor log-analytics workspace show -g "$RG" -n "$WS" --query id -o tsv 2>/dev/null)"
WS_CUST="$(az monitor log-analytics workspace show -g "$RG" -n "$WS" --query customerId -o tsv 2>/dev/null)"
WS_KEY="$(az monitor log-analytics workspace get-shared-keys -g "$RG" -n "$WS" --query primarySharedKey -o tsv 2>/dev/null)"

if [ -n "$WS_ID" ]; then
  exists az monitor app-insights component show --app "$AI" -g "$RG" || try "create application insights" az monitor app-insights component create --app "$AI" -g "$RG" -l "$LOC" --kind web --application-type web --workspace "$WS_ID"
fi
AI_CS="$(az monitor app-insights component show --app "$AI" -g "$RG" --query connectionString -o tsv 2>/dev/null)"

# ---------------------------------------------------------------------
step "5. Container registry (ACR) and sample images"
exists az acr show -n "$ACR" -g "$RG" || try "create container registry" az acr create -g "$RG" -n "$ACR" -l "$LOC" --sku Basic --admin-enabled true
try "enable ACR admin" az acr update -n "$ACR" --admin-enabled true
for IMG in backend-app frontend-app; do
  exists az acr repository show -n "$ACR" --image "${IMG}:v1" || try "import sample image ${IMG}:v1" az acr import -n "$ACR" --source mcr.microsoft.com/azuredocs/aci-helloworld:latest --image "${IMG}:v1" --force
done

# ---------------------------------------------------------------------
step "6. Managed identity"
exists az identity show -g "$RG" -n "$IDN" || try "create managed identity" az identity create -g "$RG" -n "$IDN" -l "$LOC"
ID_RES="$(az identity show -g "$RG" -n "$IDN" --query id -o tsv 2>/dev/null)"
ID_PRINCIPAL="$(az identity show -g "$RG" -n "$IDN" --query principalId -o tsv 2>/dev/null)"

# ---------------------------------------------------------------------
step "7. PostgreSQL database (takes 5 to 10 minutes)"
exists az postgres flexible-server show -g "$RG" -n "$PG" || try "create postgresql server" az postgres flexible-server create -g "$RG" -n "$PG" -l "$LOC" --admin-user dbadmin --admin-password "$DB_PASS" --tier Burstable --sku-name Standard_B1ms --version 14 --storage-size 32 --public-access None --yes
try "create database appdb" az postgres flexible-server db create -g "$RG" -s "$PG" -d appdb
try "sync admin password" az postgres flexible-server update -g "$RG" -n "$PG" --admin-password "$DB_PASS"

# ---------------------------------------------------------------------
step "8. Container instances (backend and frontend)"
ACR_LS="$(az acr show -n "$ACR" -g "$RG" --query loginServer -o tsv 2>/dev/null)"
ACR_USER="$(az acr credential show -n "$ACR" --query username -o tsv 2>/dev/null)"
ACR_PASS="$(az acr credential show -n "$ACR" --query "passwords[0].value" -o tsv 2>/dev/null)"

IDARGS=()
if [ -n "$ID_RES" ]; then IDARGS=(--assign-identity "$ID_RES"); fi
LOGARGS=()
if [ -n "$WS_CUST" ] && [ -n "$WS_KEY" ]; then LOGARGS=(--log-analytics-workspace "$WS_CUST" --log-analytics-workspace-key "$WS_KEY"); fi

ENVB=("DB_HOST=${PG}.postgres.database.azure.com" "DB_NAME=appdb" "DB_USER=dbadmin" "DB_PORT=5432")
if [ -n "$AI_CS" ]; then ENVB+=("APPLICATIONINSIGHTS_CONNECTION_STRING=$AI_CS"); fi

exists az container show -g "$RG" -n backend-container || try "create backend container" az container create -g "$RG" -n backend-container --image "$ACR_LS/backend-app:v1" --os-type Linux --cpu 1 --memory 1.5 --registry-login-server "$ACR_LS" --registry-username "$ACR_USER" --registry-password "$ACR_PASS" --dns-name-label "backend-${APP}-${SUF}" --ports 8080 --location "$LOC" "${IDARGS[@]}" "${LOGARGS[@]}" --environment-variables "${ENVB[@]}" --secure-environment-variables "DB_PASSWORD=$DB_PASS"

BACK_FQDN="$(az container show -g "$RG" -n backend-container --query ipAddress.fqdn -o tsv 2>/dev/null)"
ENVF=("BACKEND_URL=http://${BACK_FQDN}:8080")
if [ -n "$AI_CS" ]; then ENVF+=("APPLICATIONINSIGHTS_CONNECTION_STRING=$AI_CS"); fi

exists az container show -g "$RG" -n frontend-container || try "create frontend container" az container create -g "$RG" -n frontend-container --image "$ACR_LS/frontend-app:v1" --os-type Linux --cpu 1 --memory 1.5 --registry-login-server "$ACR_LS" --registry-username "$ACR_USER" --registry-password "$ACR_PASS" --dns-name-label "frontend-${APP}-${SUF}" --ports 80 --location "$LOC" "${IDARGS[@]}" "${LOGARGS[@]}" --environment-variables "${ENVF[@]}"

FRONT_FQDN="$(az container show -g "$RG" -n frontend-container --query ipAddress.fqdn -o tsv 2>/dev/null)"

for C in backend-container frontend-container; do
  CID="$(az container show -g "$RG" -n "$C" --query id -o tsv 2>/dev/null)"
  if [ -n "$CID" ] && [ -n "$WS_ID" ]; then
    try "container metrics ($C)" az monitor diagnostic-settings create -n "diag-$C" --resource "$CID" --workspace "$WS_ID" --metrics '[{"category":"AllMetrics","enabled":true}]'
  fi
done

# ---------------------------------------------------------------------
step "9. Application Gateway (takes 5 to 15 minutes)"
exists az network application-gateway show -g "$RG" -n "$GW" || try "create application gateway" az network application-gateway create -g "$RG" -n "$GW" -l "$LOC" --vnet-name "$VNET" --subnet subnet-appgateway --public-ip-address "$PIP" --sku Standard_v2 --capacity 1 --frontend-port 80 --http-settings-port 80 --http-settings-protocol Http --priority 100
if [ -n "$FRONT_FQDN" ]; then
  try "gateway backend pool" az network application-gateway address-pool update -g "$RG" --gateway-name "$GW" -n appGatewayBackendPool --servers "$FRONT_FQDN"
fi
try "gateway http settings port 80" az network application-gateway http-settings update -g "$RG" --gateway-name "$GW" -n appGatewayBackendHttpSettings --port 80

# ---------------------------------------------------------------------
step "10. Key Vault for secrets and access policies"
exists az keyvault show -n "$KV" || try "create key vault" az keyvault create -n "$KV" -g "$RG" -l "$LOC" --enable-rbac-authorization false --retention-days 7 --tags $TAGS

ME_ID="$(az ad signed-in-user show --query id -o tsv 2>/dev/null)"
if [ -n "$ME_ID" ]; then
  WHO=(--object-id "$ME_ID")
else
  WHO=(--upn "$(az account show --query user.name -o tsv 2>/dev/null)")
fi
retry 3 10 az keyvault set-policy -n "$KV" "${WHO[@]}" --secret-permissions get list set delete backup restore purge recover --certificate-permissions get list create import delete update backup restore --key-permissions get list
sleep 20

if [ -n "$ID_PRINCIPAL" ]; then
  retry 5 20 az keyvault set-policy -n "$KV" --object-id "$ID_PRINCIPAL" --secret-permissions get list --certificate-permissions get list
fi

retry 3 10 az keyvault secret set --vault-name "$KV" -n db-password --value "$DB_PASS" -o none
retry 3 10 az keyvault secret set --vault-name "$KV" -n db-connection-string --value "postgresql://dbadmin:${DB_PASS}@${PG}.postgres.database.azure.com:5432/appdb?sslmode=require" -o none
retry 3 10 az keyvault secret set --vault-name "$KV" -n acr-password --value "$ACR_PASS" -o none
retry 3 10 az keyvault secret set --vault-name "$KV" -n tls-cert-password --value "$CERT_PASS" -o none
if [ -n "$AI_CS" ]; then
  retry 3 10 az keyvault secret set --vault-name "$KV" -n appinsights-connection-string --value "$AI_CS" -o none
fi

# ---------------------------------------------------------------------
step "11. SSL/TLS certificate (self-signed) and HTTPS"
if [ -f "$CERTS/tls.pfx" ]; then
  openssl pkcs12 -in "$CERTS/tls.pfx" -passin "pass:$CERT_PASS" -noout >/dev/null 2>&1 || rm -f "$CERTS/tls.pfx"
fi
if [ ! -f "$CERTS/tls.pfx" ]; then
  openssl req -x509 -nodes -days 365 -newkey rsa:2048 -keyout "$CERTS/tls.key" -out "$CERTS/tls.crt" -subj "/CN=capstone.local/O=Capstone/C=PK" >/dev/null 2>&1
  openssl pkcs12 -export -out "$CERTS/tls.pfx" -inkey "$CERTS/tls.key" -in "$CERTS/tls.crt" -passout "pass:$CERT_PASS" >/dev/null 2>&1
fi
if [ -f "$CERTS/tls.pfx" ]; then
  echo "ok: certificate files in $CERTS"
  retry 3 10 az keyvault certificate import --vault-name "$KV" -n capstone-tls --file "$CERTS/tls.pfx" --password "$CERT_PASS"
  exists az network application-gateway ssl-cert show -g "$RG" --gateway-name "$GW" -n capstone-tls || try "upload certificate to gateway" az network application-gateway ssl-cert create -g "$RG" --gateway-name "$GW" -n capstone-tls --cert-file "$CERTS/tls.pfx" --cert-password "$CERT_PASS"
  exists az network application-gateway frontend-port show -g "$RG" --gateway-name "$GW" -n port443 || try "gateway port 443" az network application-gateway frontend-port create -g "$RG" --gateway-name "$GW" -n port443 --port 443
  exists az network application-gateway http-listener show -g "$RG" --gateway-name "$GW" -n listener-https || try "gateway https listener" az network application-gateway http-listener create -g "$RG" --gateway-name "$GW" -n listener-https --frontend-port port443 --frontend-ip appGatewayFrontendIP --ssl-cert capstone-tls
  exists az network application-gateway rule show -g "$RG" --gateway-name "$GW" -n rule-https || try "gateway https rule" az network application-gateway rule create -g "$RG" --gateway-name "$GW" -n rule-https --http-listener listener-https --rule-type Basic --address-pool appGatewayBackendPool --http-settings appGatewayBackendHttpSettings --priority 200
else
  echo "WARN: certificate not created, TLS step skipped"
fi

# ---------------------------------------------------------------------
step "12. Monitoring dashboard"
GW_IP="$(az network public-ip show -g "$RG" -n "$PIP" --query ipAddress -o tsv 2>/dev/null)"
cat > "$DOCS/dashboard.json" <<DASHEOF
{
  "location": "$LOC",
  "tags": {"hidden-title": "Capstone Monitoring Dashboard"},
  "properties": {
    "lenses": {
      "0": {
        "order": 0,
        "parts": {
          "0": {
            "position": {"x": 0, "y": 0, "colSpan": 8, "rowSpan": 3},
            "metadata": {
              "inputs": [],
              "type": "Extension/HubsExtension/PartType/MarkdownPart",
              "settings": {"content": {"settings": {"title": "Capstone overview", "subtitle": "", "content": "Resource group: $RG | Region: $LOC | Gateway: $GW (IP $GW_IP) | Frontend: $FRONT_FQDN | Backend: $BACK_FQDN | Database: $PG | Registry: $ACR | Key Vault: $KV | Log Analytics: $WS | App Insights: $AI"}}}
            }
          },
          "1": {
            "position": {"x": 8, "y": 0, "colSpan": 6, "rowSpan": 3},
            "metadata": {
              "inputs": [],
              "type": "Extension/HubsExtension/PartType/MarkdownPart",
              "settings": {"content": {"settings": {"title": "Where to look", "subtitle": "", "content": "Metrics: Azure Monitor > Metrics | Logs: $WS > Logs (ContainerInstanceLog_CL) | Alerts: Azure Monitor > Alerts (action group $AG)"}}}
            }
          }
        }
      }
    },
    "metadata": {"model": {}}
  }
}
DASHEOF
try "create dashboard" az resource create -g "$RG" --resource-type "Microsoft.Portal/dashboards" -n "dash-${APP}" --api-version 2020-09-01-preview --is-full-object --properties "$(cat "$DOCS/dashboard.json")"

# ---------------------------------------------------------------------
step "13. Alerts"
if [ -n "$ALERT_EMAIL" ]; then
  try "create action group" az monitor action-group create -g "$RG" -n "$AG" --short-name capag --action email admin "$ALERT_EMAIL"
else
  try "create action group" az monitor action-group create -g "$RG" -n "$AG" --short-name capag
fi
GW_ID="$(az network application-gateway show -g "$RG" -n "$GW" --query id -o tsv 2>/dev/null)"
PG_ID="$(az postgres flexible-server show -g "$RG" -n "$PG" --query id -o tsv 2>/dev/null)"
if [ -n "$GW_ID" ]; then
  try "alert: gateway unhealthy hosts" az monitor metrics alert create -g "$RG" -n alert-appgw-unhealthy --scopes "$GW_ID" --condition "avg UnhealthyHostCount > 0" --window-size 5m --evaluation-frequency 1m --severity 2 --action "$AG" --description "Application Gateway has unhealthy backend hosts"
fi
if [ -n "$PG_ID" ]; then
  try "alert: database CPU" az monitor metrics alert create -g "$RG" -n alert-postgres-cpu --scopes "$PG_ID" --condition "avg cpu_percent > 80" --window-size 15m --evaluation-frequency 5m --severity 2 --action "$AG" --description "PostgreSQL CPU above 80 percent"
fi
for C in backend-container frontend-container; do
  CID="$(az container show -g "$RG" -n "$C" --query id -o tsv 2>/dev/null)"
  if [ -n "$CID" ]; then
    try "alert: $C CPU" az monitor metrics alert create -g "$RG" -n "alert-${C}-cpu" --scopes "$CID" --condition "avg CpuUsage > 800" --window-size 5m --evaluation-frequency 1m --severity 3 --action "$AG" --description "Container CPU is high"
  fi
done

# ---------------------------------------------------------------------
step "14. Compliance and governance: tags on everything"
try "tag resource group" az group update -n "$RG" --tags $TAGS
while IFS= read -r RID; do
  try "tag ${RID##*/}" az tag update --resource-id "$RID" --operation Merge --tags $TAGS </dev/null
done < <(az resource list -g "$RG" --query "[].id" -o tsv 2>/dev/null)

# ---------------------------------------------------------------------
step "15. Backup strategy"
try "database backup retention 14 days" az postgres flexible-server update -g "$RG" -n "$PG" --backup-retention 14
exists az backup vault show -g "$RG" -n "$RSV" || try "create recovery services vault" az backup vault create -g "$RG" -n "$RSV" -l "$LOC"
for S in db-password db-connection-string acr-password tls-cert-password appinsights-connection-string; do
  rm -f "$BK/$S.bak"
  try "backup secret $S" az keyvault secret backup --vault-name "$KV" -n "$S" --file "$BK/$S.bak"
done
rm -f "$BK/capstone-tls.bak"
try "backup certificate capstone-tls" az keyvault certificate backup --vault-name "$KV" -n capstone-tls --file "$BK/capstone-tls.bak"
az group export -g "$RG" --skip-all-params -o json > "$BK/rg-template.json" 2>/dev/null || echo "WARN: template export skipped"

cat > "$DOCS/BACKUP-STRATEGY.md" <<BKEOF
# Backup strategy - $RG

| Item | How it is protected | Retention |
|------|---------------------|-----------|
| PostgreSQL $PG | Automatic daily backups, point-in-time restore | 14 days |
| Key Vault $KV | Soft delete, plus backup files in $BK | 7 days soft delete |
| Infrastructure | This script and ARM export in $BK/rg-template.json | Keep in Git |
| Container images | Stored in registry $ACR | Until deleted |
| Recovery Services vault | $RSV is empty, ready for VM or file-share backups | Policy based |

Restore the database: Azure portal > $PG > Backup and restore, or
az postgres flexible-server restore -g $RG -n NEW-SERVER-NAME --source-server $PG
BKEOF

step "Finished"
echo "Read any WARN lines above before call"
