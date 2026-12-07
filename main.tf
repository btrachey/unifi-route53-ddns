terraform {

  backend "s3" {
    bucket = "btrachey-terraformstate"
    region = "us-east-1"
    key    = "unifi-route53-ddns-303willow"
    profile = "personal"
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "5.76.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "2.6.0"
    }
  }
}

provider "aws" {
  region = var.region

  profile = "personal"

  default_tags {
    tags = var.common_tags
  }
}
