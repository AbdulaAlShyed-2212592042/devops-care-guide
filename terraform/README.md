# Terraform infrastructure

This root module creates one Ubuntu 24.04 EC2 application host, a security
group, an EC2 instance profile, and a CloudWatch log group. Staging and
production use separate variable and remote-state configurations.

## Security and design

- The default VPC and one of its subnets are selected when `vpc_id` and
  `subnet_id` are null. Set those variables to use a different VPC/subnet.
  Custom subnets must provide outbound internet access (directly or through
  NAT) for package installation, ECR, SSM, and CloudWatch Logs.
- Only the application TCP port is open by default. Its default CIDR is
  `0.0.0.0/0` for an initially reachable assessment host; restrict
  `allowed_application_cidrs` to intended clients, especially in production.
  The production variables example uses the non-routable `203.0.113.0/24`
  documentation range as a safe placeholder; replace it before applying.
  SSH is disabled by default; prefer SSM Session Manager. Enabling SSH requires
  both an existing key pair and explicit source CIDRs.
- Egress is limited to TCP 80 and 443 for package repositories and AWS APIs.
- The EC2 role uses the AWS-managed `AmazonSSMManagedInstanceCore` policy for
  the SSM agent. ECR image-pull permissions are restricted to the configured
  repository, and CloudWatch Logs write access is limited to this log group.
- Docker's `awslogs` driver sends container output to the configured log
  group. The instance installs Docker and AWS CLI and provides
  `/usr/local/bin/ecr-login` to refresh ECR's short-lived authorization token.
- The root EBS volume is encrypted, and instance metadata requires IMDSv2.
- The Ubuntu AMI is discovered from Canonical's account at plan time. The
  Terraform provider constraint is `~> 5.0`; commit the generated
  `terraform/.terraform.lock.hcl` to record the exact selected provider build.

## S3 backend bootstrap

The backend bucket must exist before `terraform init`. No bucket or other AWS
resource is created by Terraform during initialization. The following commands
are examples for an operator to run when bootstrapping the backend. Use an AWS
identity with permission to create/configure the bucket, then enable
versioning, encryption, and public access blocking. For example:

```bash
export AWS_REGION=us-east-1
export STATE_BUCKET=replace-with-a-globally-unique-bucket-name

# For us-east-1, omit --create-bucket-configuration. For other regions, add:
# --create-bucket-configuration "LocationConstraint=$AWS_REGION"
aws s3api create-bucket \
  --bucket "$STATE_BUCKET" \
  --region "$AWS_REGION"

aws s3api put-bucket-versioning \
  --bucket "$STATE_BUCKET" \
  --versioning-configuration Status=Enabled

aws s3api put-public-access-block \
  --bucket "$STATE_BUCKET" \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

aws s3api put-bucket-encryption \
  --bucket "$STATE_BUCKET" \
  --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
```

Keep the bucket private and consider enforcing TLS with a bucket policy. The
Terraform identity needs `s3:ListBucket` on the bucket, `s3:GetObject` and
`s3:PutObject` on the environment state object, and `s3:GetObject`,
`s3:PutObject`, and `s3:DeleteObject` on its `.tflock` object. Terraform's
native S3 lockfile support is enabled with `use_lockfile = true`; no DynamoDB
table is used.

## Initialize and plan an environment

Copy the chosen environment's examples, then replace the backend bucket
placeholder and adjust region, CIDRs, and network settings as needed. Local
`backend.hcl` files are ignored by the repository.

```bash
cp terraform/environments/staging/backend.hcl.example \
  terraform/environments/staging/backend.hcl
cp terraform/environments/staging/terraform.tfvars.example \
  terraform/environments/staging/terraform.tfvars

terraform -chdir=terraform init \
  -backend-config=environments/staging/backend.hcl
terraform -chdir=terraform plan \
  -var-file=environments/staging/terraform.tfvars
```

For production, use the matching files under
`terraform/environments/production/`. The backend examples use distinct state
keys, so the two environments do not share state. Do not put AWS credentials
in Terraform files; use the AWS CLI credential chain, an assumed role, or
environment-provided credentials.

## Prerequisites and scope

- An AWS account and region with a default VPC/subnet, or supplied VPC/subnet
  IDs. The selected subnet needs a route for outbound access.
- An existing ECR repository matching `ecr_repository_name` in the same AWS
  account and region; this module grants pull access but does not create the
  repository.
- An AWS identity authorized to read VPC/subnet/AMI metadata and create EC2,
  IAM roles/profiles/policies, security groups, and CloudWatch log groups,
  including `iam:PassRole`.
- Terraform 1.10 or later and AWS CLI credentials for the backend and provider.

When connecting this host to the existing GitHub Actions deployment, set
`ECR_REPOSITORY` to the same repository name, `EC2_INSTANCE_ID` to the
`instance_id` output, and `APP_HOST_PORT` to the configured
`application_port` (8080 by default). GitHub OIDC deployment roles are managed
outside this Terraform configuration.

The instance itself is not created until an operator reviews a plan and
explicitly runs `terraform apply`. No apply has been run as part of this setup.
