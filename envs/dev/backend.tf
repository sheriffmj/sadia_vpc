terraform {
  backend "s3" {
    bucket       = "sadia-tfstate-dev-9e21ddcb"
    key          = "sadia/dev/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
  }
}