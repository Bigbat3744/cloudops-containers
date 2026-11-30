output "repository_url" {
  value = aws_ecr_repository.app.repository_url
}

output "github_push_role_arn" { 
  value = aws_iam_role.github_push.arn
}

