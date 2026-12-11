# ══════════════════════════════════════════════════════════════════════════════
# AI Gateway (AIG)
# ══════════════════════════════════════════════════════════════════════════════

# ── AIG FQDN ──────────────────────────────────────────────────────────────────
#
# AWS-generated public DNS name of the AIG's Elastic IP
# (ec2-<ip-with-dashes>.<region>.compute.amazonaws.com). This is the common name
# (CN) of the AIG certificate.

locals {
  aig_fqdn = aws_eip.aig.public_dns

  # AI Guardrails service host, set on the AIG by the bootstrap secret and
  # re-checked by the bastion's aig-cert-setup.sh (hostconfig API).
  guardrails_host = "http://${var.guardrails_private_ip}:8080/invocations"

  # SSM parameter the bastion's aig-cert-setup.sh writes the AIG's readiness to
  aig_ready_parameter = "/${var.aws_object_unique_prefix}/aig-ready"
}

# ── Netskope: register appliance + generate enrollment token ──────────────────
#
# The appliance is registered with the AIG's Elastic IP before the EC2 instance
# is created — the enrollment token depends on the appliance ID, which in turn
# depends on the known public DNS FQDN. The instance self-enrolls at first boot by
# reading the bootstrap secret.

resource "netskope_aig_appliance" "this" {
  name = var.aig_netskope_name
  host = aws_eip.aig.public_dns

  ports = {
    https = { enable = true, port = 443 }
    http  = { enable = false, port = 80 }
  }
}

resource "netskope_aig_appliance_enrollment_token" "this" {
  appliance_id = netskope_aig_appliance.this.id
}

# ── Secrets Manager: AIG bootstrap secret ─────────────────────────────────────
#
# The AIG reads this secret at first boot to self-enroll with the Netskope
# tenant. The ai_guardrails block automatically configures the Guardrails
# service host during enrollment — no manual CLI step required.
#
# dlp.host uses the hostname (not bare IP) because the AIG's Go TLS stack
# validates the certificate against the host string. A bare IP causes
# verification against an empty string even when an IP SAN is present.
# Route 53 resolves var.dlpod_hostname → var.dlpod_private_ip within the VPC.

resource "aws_secretsmanager_secret" "aig_bootstrap" {
  name                    = local.secret_name
  description             = "Netskope AIG automated bootstrap — enrollment token and AI Guardrails config"
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret_version" "aig_bootstrap" {
  secret_id = aws_secretsmanager_secret.aig_bootstrap.id
  secret_string = jsonencode({
    bootstrap        = true
    enrollment_token = netskope_aig_appliance_enrollment_token.this.enrollment_token
    # The bootstrap payload key is "host" (the AIG rejects "host_url" with HTTP 400,
    # "ai_guardrails.host is a required field"). The Configuration API's hostconfig
    # endpoint uses host_url instead; aig-cert-setup.sh re-checks and sets the host
    # through that API after enrollment.
    ai_guardrails = {
      host = local.guardrails_host
    }
    dlp = {
      certificate = data.local_file.ca_cert.content
      host        = "https://${var.dlpod_hostname}"
    }
  })
}

# ── AIG — IAM ─────────────────────────────────────────────────────────────────

resource "aws_iam_role" "aig" {
  name = "${local.aig_name}-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "aig_read_secret" {
  name = "${local.aig_name}-read-bootstrap-secret"
  role = aws_iam_role.aig.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "ReadAIGBootstrapSecret"
      Effect   = "Allow"
      Action   = "secretsmanager:GetSecretValue"
      Resource = aws_secretsmanager_secret.aig_bootstrap.arn
    }]
  })
}

resource "aws_iam_instance_profile" "aig" {
  name = "${local.aig_name}-instance-profile"
  role = aws_iam_role.aig.name
}

# ── AIG — Security Group ──────────────────────────────────────────────────────

resource "aws_security_group" "aig" {
  name        = "${local.aig_name}-sg"
  description = "Netskope AI Gateway"
  vpc_id      = aws_vpc.this.id

  # No rule at all when the list is empty (an ingress block needs a source)
  dynamic "ingress" {
    for_each = length(var.aig_allowed_cidr_blocks) > 0 ? [1] : []

    content {
      description = "HTTPS proxy"
      from_port   = 443
      to_port     = 443
      protocol    = "tcp"
      cidr_blocks = var.aig_allowed_cidr_blocks
    }
  }

  egress {
    description = "All outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${local.aig_name}-sg" }
}

# ── AIG — EC2 Instance ────────────────────────────────────────────────────────

resource "aws_instance" "aig" {
  ami                    = var.aig_ami_id
  instance_type          = var.aig_instance_type
  subnet_id              = aws_subnet.public.id
  private_ip             = var.aig_private_ip
  iam_instance_profile   = aws_iam_instance_profile.aig.name
  vpc_security_group_ids = [aws_security_group.aig.id]
  key_name               = local.aig_key_pair_name

  user_data = jsonencode({
    bootstrap_secret = aws_secretsmanager_secret.aig_bootstrap.name
  })

  # The Marketplace AMI's block device mapping sets DeleteOnTermination=false,
  # which would leave the 300 GB root volume behind on terraform destroy.
  # volume_size is not set, so the AMI's size is kept.
  root_block_device {
    delete_on_termination = true
  }

  tags = { Name = local.aig_name }

  # The two gates have count 0 unless wait_for_guardrails_to_deploy_aig and
  # wait_for_dlpod_to_deploy_aig are true, so the AIG waits only for the
  # components it is told to wait for.
  depends_on = [
    aws_secretsmanager_secret_version.aig_bootstrap,
    null_resource.guardrails_ready,
    null_resource.dlpod_ready,
  ]
}

resource "aws_eip_association" "aig" {
  instance_id   = aws_instance.aig.id
  allocation_id = aws_eip.aig.id
}

# ── AIG readiness gate ────────────────────────────────────────────────────────
#
# The bastion's aig-cert-setup.service writes the AIG's progress to this
# parameter (enrollment, certificate, DLP and AI Guardrails configuration) and
# sets it to "healthy:<AIG instance id>" once every check has passed. Terraform
# creates the parameter so it is deleted on destroy (the bastion is destroyed
# first); the value belongs to the bastion, so Terraform ignores changes to it.
#
# The parameter exists only while the bastion does (var.enable_bastion). Disabling
# the bastion deletes it and enabling it again creates it with the initial value,
# so a "healthy" left from an earlier bastion can never satisfy the gate.

resource "aws_ssm_parameter" "aig_ready" {
  count = var.enable_bastion ? 1 : 0

  name  = local.aig_ready_parameter
  type  = "String"
  value = "Waiting for the bastion to report"

  lifecycle {
    ignore_changes = [value]
  }
}

# Polls the parameter until it reads healthy for this AIG instance, so
# terraform apply does not finish before the AIG is enrolled and configured.
# Matching the instance ID means a value left by an earlier AIG can never satisfy
# the gate, so it needs no stale-value cleanup. Stops early if the status starts
# with "FAILED:". Re-runs when the AIG or bastion is replaced.
#
# Needs the bastion, which does the checks and writes the parameter, so it exists
# only when enable_bastion and wait_for_aig_to_complete_template are both true.

resource "null_resource" "aig_ready" {
  count = var.enable_bastion && var.wait_for_aig_to_complete_template ? 1 : 0

  triggers = {
    aig_instance_id     = aws_instance.aig.id
    bastion_instance_id = aws_instance.bastion[0].id
  }

  provisioner "local-exec" {
    command = <<-EOF
      echo "Waiting for the AIG to be enrolled and configured (up to 60 minutes)..."
      WANT="healthy:${aws_instance.aig.id}"
      LAST=
      n=0
      while true; do
        STATUS=$(aws ssm get-parameter \
            --name "${local.aig_ready_parameter}" \
            --region ${var.aws_region} \
            --query "Parameter.Value" \
            --output text 2>/dev/null || true)
        [ "$STATUS" = "$WANT" ] && break
        case "$STATUS" in
          FAILED:*)
            printf "%s %s\n" "$(date '+%H:%M:%S')" "$STATUS"
            echo "ERROR: an AIG setup step failed permanently. See /var/log/aig-cert-setup.log on the bastion."
            exit 1
            ;;
        esac
        n=$((n + 1))
        if [ $n -ge 360 ]; then
          echo "ERROR: the AIG was not ready within 60 minutes."
          exit 1
        fi
        [ -n "$STATUS" ] || STATUS="(aig-ready parameter not set yet)"
        if [ "$STATUS" != "$LAST" ] || [ $((n % 6)) -eq 0 ]; then
          printf "%s %s\n" "$(date '+%H:%M:%S')" "$STATUS"
          LAST="$STATUS"
        fi
        sleep 10
      done
      echo "The AIG is enrolled and configured."
    EOF
  }

  depends_on = [
    aws_instance.aig,
    aws_eip_association.aig,
    aws_instance.bastion,
    aws_ssm_parameter.aig_ready,
  ]
}
