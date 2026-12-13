# ☁️ Azure Infrastructure Automation

*One Bash script. A whole Azure environment.* ⚡

My Azure capstone project, built with the Azure CLI.

## 🚀 What it creates

| Area | Azure service |
|---|---|
| Network | VNet, subnets, NSGs, public IP |
| Entry point | Application Gateway (HTTP and HTTPS) |
| Compute | Container Registry, Container Instances |
| Data | PostgreSQL Flexible Server |
| Secrets | Key Vault, Managed Identity |
| Monitoring | Log Analytics, Application Insights, alerts, dashboard |
| Recovery | Database backups, Key Vault backups |

## 🧭 Traffic flow

text
User → Application Gateway → Frontend container


## ▶️ How to run

You need Bash, Azure CLI, OpenSSL and an Azure subscription.

bash
git clone https://github.com/farhadalizahid/azure-infra-automation.git
cd azure-infra-automation
bash capstone-full.sh 2>&1 | tee run.log
grep WARN run.log


The script asks for two passwords. Resource names must be unique, so set your own suffix, for example SUF=12345 bash capstone-full.sh.

## ⚠️ Current limitations

- Containers run a sample hello-world image, not a real application.
- The backend does not respond on port 8080.
- Containers and database are not inside the VNet.
- The database has no public access, so the containers cannot reach it yet.
- HTTPS uses a self-signed certificate.
- The latest fixes still need a full test run.

## 🔮 Next steps

- Deploy a real frontend and backend
- Connect them to the database over private networking

## 🧹 Clean up (avoid charges)

bash
az group delete -n rg-capstone-project --yes


## 👤 Author

*Farhad Ali Zahid*, AI Operations student at Al Nafi

🔗 [Connect with me on LinkedIn](https://www.linkedin.com/in/farhad-ali-zahid-99a846446)
