# laegeskift
cronjob til at holde øje med læger der er åbne for patienttilgang

Scriptet sender en besked via ntfy.sh til din mobil telefon via et id.

Id'et sættes som secret under 
Settings → Secrets and variables → Actions → Secrets -> NTFY_TOPIC

Postnumre sættes som variabel under 

Settings → Secrets and variables → Actions → Variables

Et cron-job er konfigureret i .github/workflows/check.yml
