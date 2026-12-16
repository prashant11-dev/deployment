# Run the `deployment` app on ECS Fargate (with RDS Postgres)

Region: `us-east-1` · Image: `public.ecr.aws/h9g3d6c4/deployment:latest` (ARM64)

Run every command from the project root, in **one terminal session**: later steps
reuse shell variables (`$APP_SG`, `$DB_HOST` ...) set by earlier ones. If you open a
new terminal, re-run the `VPC_ID` / `SUBNETS` lines and re-fetch the others.

## Concepts in 30 seconds

| Term | What it is | docker-compose equivalent |
|---|---|---|
| **Cluster** | A named group that tasks/services run in | — |
| **Task definition** | Blueprint: image, CPU/RAM, env vars, ports, logs | the `app:` block |
| **Task** | One running copy of a task definition | `docker run` |
| **Service** | Keeps N tasks running, restarts them if they die | `restart: unless-stopped` |
| **Fargate** | AWS runs the server for you; you only pay per task | — |
| **Execution role** | IAM role ECS uses to pull the image, read secrets, write logs | — |

---

## Step 1 — Network: find the VPC and create two security groups

```bash
VPC_ID=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
SUBNETS=$(aws ec2 describe-subnets --filters Name=vpc-id,Values=$VPC_ID --query 'Subnets[].SubnetId' --output text | tr '\t' ',')
echo $VPC_ID $SUBNETS

# App firewall: allow the world to reach port 8080
APP_SG=$(aws ec2 create-security-group --group-name deployment-app-sg \
  --description "ECS app" --vpc-id $VPC_ID --query GroupId --output text)
aws ec2 authorize-security-group-ingress --group-id $APP_SG --protocol tcp --port 8080 --cidr 0.0.0.0/0

# DB firewall: allow ONLY the app's security group to reach Postgres
DB_SG=$(aws ec2 create-security-group --group-name deployment-db-sg \
  --description "RDS for deployment app" --vpc-id $VPC_ID --query GroupId --output text)
aws ec2 authorize-security-group-ingress --group-id $DB_SG --protocol tcp --port 5432 --source-group $APP_SG
```

**Why:** the database is never exposed to the internet. Only containers wearing
`deployment-app-sg` can connect to it, which replaces the private docker-compose network.

## Step 2 — Database: create RDS Postgres (~10 min)

```bash
# Pick a 17.x version from this list
aws rds describe-db-engine-versions --engine postgres \
  --query 'DBEngineVersions[?starts_with(EngineVersion,`17`)].EngineVersion' --output text

aws rds create-db-instance \
  --db-instance-identifier deployment-db \
  --engine postgres --engine-version <17.x-from-above> \
  --db-instance-class db.t4g.micro \
  --allocated-storage 20 --storage-type gp3 \
  --db-name taskdb \
  --master-username postgres \
  --manage-master-user-password \
  --vpc-security-group-ids $DB_SG \
  --no-publicly-accessible \
  --backup-retention-period 0

aws rds wait db-instance-available --db-instance-identifier deployment-db   # blocks until ready

DB_HOST=$(aws rds describe-db-instances --db-instance-identifier deployment-db \
  --query 'DBInstances[0].Endpoint.Address' --output text)
SECRET_ARN=$(aws rds describe-db-instances --db-instance-identifier deployment-db \
  --query 'DBInstances[0].MasterUserSecret.SecretArn' --output text)
echo $DB_HOST; echo $SECRET_ARN
```

**Why `--manage-master-user-password`:** AWS generates the password and stores it in
Secrets Manager as JSON `{"username": ..., "password": ...}`. You never see it or put it in
a file; ECS injects it into the container at start-up.

## Step 3 — Fill in the placeholders in the JSON files

```bash
sed -i '' -e "s|DB_HOST_PLACEHOLDER|$DB_HOST|" -e "s|SECRET_ARN_PLACEHOLDER|$SECRET_ARN|g" ecs/task-definition.json
sed -i '' -e "s|SECRET_ARN_PLACEHOLDER|$SECRET_ARN|" ecs/secret-policy.json
grep -n PLACEHOLDER ecs/*.json || echo "all filled in"
```

Open `ecs/task-definition.json` and read it. Every field maps to something in
`docker-compose.yml` or the `Dockerfile`.

## Step 4 — IAM execution role

```bash
aws iam create-role --role-name ecsTaskExecutionRole \
  --assume-role-policy-document file://ecs/execution-role-trust.json
aws iam attach-role-policy --role-name ecsTaskExecutionRole \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
aws iam put-role-policy --role-name ecsTaskExecutionRole --policy-name read-db-secret \
  --policy-document file://ecs/secret-policy.json
```

- **Trust policy** (`execution-role-trust.json`): who may use the role (the ECS tasks service).
- **Managed policy**: pull images and write CloudWatch logs.
- **Inline policy** (`secret-policy.json`): read only *this one* DB secret.

## Step 5 — Log group, cluster, task definition

```bash
aws logs create-log-group --log-group-name /ecs/deployment
aws ecs create-cluster --cluster-name deployment-cluster
aws ecs register-task-definition --cli-input-json file://ecs/task-definition.json
```

Each `register-task-definition` creates a new **revision** (`deployment-app:1`, `:2`, ...).

## Step 6 — One-time schema creation (run once with the `dev` profile)

The `prod` profile uses `ddl-auto=validate`, so it **fails on an empty database**. Run one
task with the profile overridden to `dev` (`ddl-auto=update`) so Hibernate creates the tables:

```bash
NET="awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$APP_SG],assignPublicIp=ENABLED}"

TASK_ARN=$(aws ecs run-task --cluster deployment-cluster --launch-type FARGATE \
  --task-definition deployment-app \
  --network-configuration "$NET" \
  --overrides '{"containerOverrides":[{"name":"app","environment":[{"name":"SPRING_PROFILES_ACTIVE","value":"dev"}]}]}' \
  --query 'tasks[0].taskArn' --output text)

aws logs tail /ecs/deployment --follow     # wait for "Started DeploymentApplication", then Ctrl+C
aws ecs stop-task --cluster deployment-cluster --task $TASK_ARN
```

**Why `assignPublicIp=ENABLED`:** the task needs internet access to pull the image from
`public.ecr.aws`. Without it the task fails with `CannotPullContainerError`.

## Step 7 — Create the service (prod profile, always on)

```bash
aws ecs create-service --cluster deployment-cluster --service-name deployment-service \
  --task-definition deployment-app --desired-count 1 --launch-type FARGATE \
  --network-configuration "$NET"

aws ecs wait services-stable --cluster deployment-cluster --services deployment-service
```

## Step 8 — Find the public IP and test it

```bash
TASK=$(aws ecs list-tasks --cluster deployment-cluster --service-name deployment-service \
  --query 'taskArns[0]' --output text)
ENI=$(aws ecs describe-tasks --cluster deployment-cluster --tasks $TASK \
  --query "tasks[0].attachments[0].details[?name=='networkInterfaceId'].value" --output text)
IP=$(aws ec2 describe-network-interfaces --network-interface-ids $ENI \
  --query 'NetworkInterfaces[0].Association.PublicIp' --output text)

curl http://$IP:8080/api/tasks
```

The IP **changes every time the task restarts**. A stable URL needs an Application Load
Balancer (~$16/month), which is a good next thing to learn.

---

## Deploying a new version later

```bash
# build -> push new image to ECR, then:
aws ecs update-service --cluster deployment-cluster --service deployment-service --force-new-deployment
```

## Troubleshooting

See why a task stopped:
```bash
aws ecs describe-tasks --cluster deployment-cluster --tasks <task-arn> \
  --query 'tasks[0].{stop:stoppedReason,container:containers[0].reason,exit:containers[0].exitCode}'
aws logs tail /ecs/deployment --since 15m
```

| Symptom | Likely cause |
|---|---|
| `CannotPullContainerError` | `assignPublicIp` not ENABLED |
| `ResourceInitializationError ... secrets` | Step 4 inline policy missing, or wrong ARN in it |
| `exec format error` | `runtimePlatform` isn't ARM64 (the image is ARM64) |
| `Schema-validation: missing table` | Step 6 skipped |
| `Connection ... timed out` to the DB | DB security group doesn't allow `deployment-app-sg` |
| `curl` hangs | App SG missing port 8080, or the task is still starting |

## Cost (approx., us-east-1, running 24/7)

- Fargate ARM 0.5 vCPU / 1 GB: ~$14/month
- RDS db.t4g.micro + 20 GB: free tier for 12 months on new accounts, otherwise ~$15/month
- Public IPv4: ~$3.60/month · Secrets Manager secret: $0.40/month

## Clean up (delete everything, in this order)

```bash
aws ecs update-service --cluster deployment-cluster --service deployment-service --desired-count 0
aws ecs delete-service --cluster deployment-cluster --service deployment-service --force
aws ecs delete-cluster --cluster deployment-cluster
aws rds delete-db-instance --db-instance-identifier deployment-db --skip-final-snapshot --delete-automated-backups
aws rds wait db-instance-deleted --db-instance-identifier deployment-db
aws ec2 delete-security-group --group-id $DB_SG
aws ec2 delete-security-group --group-id $APP_SG
aws logs delete-log-group --log-group-name /ecs/deployment
aws iam delete-role-policy --role-name ecsTaskExecutionRole --policy-name read-db-secret
aws iam detach-role-policy --role-name ecsTaskExecutionRole --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
aws iam delete-role --role-name ecsTaskExecutionRole
```
