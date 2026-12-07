# Scoped IAM identity for certbot's Route53 DNS-01 challenge (certbot-dns-route53 plugin),
# used by nginx+certbot reverse proxies issuing certs for *.ts.bwt.sh services.
# Deliberately NOT the root/personal profile used elsewhere in this repo for deploys —
# these credentials get placed on service hosts (DGX Spark, brians-mbp), so blast radius
# is capped to this one hosted zone.

data "aws_iam_policy_document" "certbot_dns01_policy_document" {
  statement {
    effect = "Allow"

    actions = [
      "route53:ListHostedZones"
    ]

    resources = ["*"]
  }

  statement {
    effect = "Allow"

    actions = [
      "route53:GetChange"
    ]

    resources = ["arn:aws:route53:::change/*"]
  }

  statement {
    effect = "Allow"

    actions = [
      "route53:ChangeResourceRecordSets"
    ]

    resources = ["arn:aws:route53:::hostedzone/${var.hostedZoneId}"]
  }
}

resource "aws_iam_user" "certbot_dns01" {
  name = "certbot-route53-dns01-bwt-sh"
}

resource "aws_iam_policy" "certbot_dns01_policy" {
  description = "Minimal permissions for certbot-dns-route53 to complete DNS-01 challenges for the bwt.sh zone"
  name_prefix = "certbot_route53_dns01"
  policy      = data.aws_iam_policy_document.certbot_dns01_policy_document.json
}

resource "aws_iam_user_policy_attachment" "certbot_dns01_attachment" {
  user       = aws_iam_user.certbot_dns01.name
  policy_arn = aws_iam_policy.certbot_dns01_policy.arn
}

resource "aws_iam_access_key" "certbot_dns01_key" {
  user = aws_iam_user.certbot_dns01.name
}

output "certbot_dns01_access_key_id" {
  value = aws_iam_access_key.certbot_dns01_key.id
}

output "certbot_dns01_secret_access_key" {
  value     = aws_iam_access_key.certbot_dns01_key.secret
  sensitive = true
}
