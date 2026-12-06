# SSO roles created by Identity Center. The suffix is random per account,
# so they're found by name pattern instead of hard-coded.
data "aws_iam_roles" "sso_admin" {
  name_regex  = "^AWSReservedSSO_PlatformAdmin_[0-9a-f]{16}$"
  path_prefix = "/aws-reserved/sso.amazonaws.com/"
}

data "aws_iam_roles" "sso_readonly" {
  name_regex  = "^AWSReservedSSO_ReadOnly_[0-9a-f]{16}$"
  path_prefix = "/aws-reserved/sso.amazonaws.com/"
}