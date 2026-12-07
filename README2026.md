# HIVE-Engine Auto Witness Monitor (HE-AWM)

This is a bash script to automate the Hive-Engine Witness node registration status and avoid missed blocks.

This is a modified version of the original code, use he_awm2026.sh as the bash script for the updated version.

## Disclaimer
This script needs to be (potentially) modified if the Hive-Engine code changes, therefore always double check the `Optimised for:` comment section inside the script.
The main focus is to allow a node to live without disrupting the network in case of problematic situations, hence it can unregister temporarily your witness or stop the node.
Until a new flag is added (for dry run) make due deliegence before executing this script.
Runnning this script will only take actions passively to what happens to your node log, in terms of node (un)registration and node stop/start status.

## `he_awm2026.sh`
Name of the executable bash script that runs on the same folder of the HIVE-Engine witness code. Simple set up log into your server via terminal, navigate to your hivesmartcontractsfolder - nano he_awm2026.sh and then copy the code from the file he_awm2026.sh on here into nano and save.

## Configurables
At the start of the script you must change WITNESS_NAME="teamuksupport" to your hiveengine witness name on the node you are running it on. You must also change PM2_NODE_NAME="engwit" to the name you give app.js when you start pm2 - ie pm2 start app.js --no-treekill  --name engwit --kill-timeout 10000 --no-autorestart --node-args="--no-node-snapshot"
There are lots of optional extras to adjust, the most interesting is DISABLE_AT=10 - which is how many blocks behind your node gets before it is disabled - adjust this as you see fit

Optional you can put your e-mail details into the script, or for more security nano .he-awm-secrets and paste in the contents from the file .he-awm-secrets. Save and chmod 600 then nano .he-awm-secrets again, change the yourgmail@gmail.com to your gmail account, change SMTP_APP_PASSWORD="abcd efgh ijkl mnop" to the app password created at myaccount.google.com/apppasswords - this is not your gmail password, you must create an app password at that page. Change EMAIL_TO="you@example.com" to the address you wish to be notified about events.

## How to start
Review the script contents and modify at your leisure any initial status or thresholds. Make the script executable chmod +x he_awm2026.sh . To ensure it runs if your terminal windows closes screen -S hiveengineawm or whatever you will remember what it is. Then simply execute the script:
```
[your_hive_engine_witness_folder]> ./he_awm2026.sh
```

## How to stop
Ctrl+C or kill the pid from the script (use `ps -ef | grep he_awm2026.sh` to find it)

## Start with log and screen output
```
[your_hive_engine_witness_folder]> ./he_awm2026.sh 2>&1 | tee -a he_awm.log
```

# Features


# Feedback / Contacts
Feel free to submit any feature requests/bugs via github or to contact me on HIVE via @forykw account for original or @c0ff33a for he_awm2026.sh
