locals {
  api_image = "${data.aws_ecr_repository.app.repository_url}:bootstrap"

  # Plain env vars — non-secret config.
  # Bootstrap defaults — Terraform sets these once. Ongoing value changes go through
  # taskdef-edit.sh; this file will drift from live values and that's expected
  api_env_vars = [
    { name = "HTTP_ADDR", value = ":8080" },
    { name = "JWT_ACCESS_TTL", value = "15m" },
    { name = "REFRESH_TTL", value = "720h" },
    { name = "LOG_LEVEL", value = "info" },
    { name = "AWS_REGION", value = var.aws_region },
    { name = "DB_HOST", value = aws_db_instance.main.address },
    { name = "DB_PORT", value = tostring(aws_db_instance.main.port) },
    { name = "DB_NAME", value = aws_db_instance.main.db_name },
    { name = "DB_SSLMODE", value = "require" },
    # ARN (not the value) of the RDS-managed master secret. The app fetches the
    # password from here on each new DB connection, so an automatic password
    # rotation is picked up as connections recycle — no task restart needed.
    # DB_PASSWORD (injected below) remains the startup/fallback credential.
    { name = "DB_SECRET_ARN", value = aws_db_instance.main.master_user_secret[0].secret_arn },
    { name = "EVENTS_QUEUE_URL", value = aws_sqs_queue.events.url },
    { name = "ENRICHED_EVENTS_QUEUE_URL", value = aws_sqs_queue.events_enriched.url },
    { name = "INTERESTS_QUEUE_URL", value = aws_sqs_queue.interests.url },
    { name = "INGEST_WORKERS", value = tostring(var.ingest_workers) },
    { name = "TICKETMASTER_CITY", value = var.ticketmaster_city },
    { name = "TEI_ENDPOINT", value = "http://tei.${var.app_name_prefix}.local" },
    { name = "ICAL_BASE_URL", value = "https://api.${var.domain_name}" },
    { name = "CORS_ALLOWED_ORIGINS", value = "https://${var.domain_name},https://www.${var.domain_name}" },
    { name = "SPOTIFY_REDIRECT_URI", value = "https://${var.domain_name}/integrations/spotify/callback" },
    { name = "TRUST_PROXY", value = "true" },
    { name = "EMAIL_SENDER", value = "ses" },
    { name = "EMAIL_FROM_ADDRESS", value = "noreply@${var.domain_name}" },
    { name = "APP_BASE_URL", value = "https://${var.domain_name}" },
    # Duplicates ICAL_BASE_URL above. Consolidating them is a deliberate
    # follow-up: renaming an env var that reaches prod only through a manual
    # taskdef step is its own rollout risk and does not belong bundled with a
    # feature.
    { name = "API_BASE_URL", value = "https://api.${var.domain_name}" },
    # DEPLOYMENT — these two are NEW env vars, and merging is not enough to get
    # them onto a running task. aws_ecs_task_definition.api below ignores
    # container_definitions, and ci/buildspec-app.yml registers each revision
    # from the CURRENT LIVE definition with only the image swapped. So neither
    # Terraform nor the app pipeline can introduce a name that is not already
    # live; these entries only matter for a from-scratch bootstrap.
    #
    # After merging, run against every family that runs this binary — hwh-api
    # plus the three scheduled families, which share local.api_env_vars and
    # call the same config.Load():
    #
    #   scripts/taskdef-edit.sh --set-env POSTER_FUNCTION_URL=... \
    #                           --set-env POSTERS_BUCKET=... --deploy
    #
    # config.Load() now refuses to start without both, so a task that missed
    # this step crash-loops loudly instead of returning 202 for every poster
    # and failing each one invisibly in the background. See the DEPLOYMENT
    # section of docs/superpowers/specs/2026-08-10-poster-proxy-design.md.
    { name = "POSTER_FUNCTION_URL", value = aws_lambda_function_url.mastra_handler.function_url },
    { name = "POSTERS_BUCKET", value = aws_s3_bucket.posters.id },
  ]

  # Secret env vars — pulled from Secrets Manager.
  # Bootstrap defaults — Terraform sets these once. Ongoing value changes go through
  # taskdef-edit.sh; this file will drift from live values and that's OK
  api_secrets = [
    # DB_USER/DB_PASSWORD use ECS JSON-key secret refs against the RDS-managed
    # master secret: "<secret-arn>:<json-key>:<version-stage>:<version-id>".
    # Empty version-stage/version-id => latest AWSCURRENT, so a password rotation
    # is picked up on the next task start.
    { name = "DB_USER", valueFrom = "${aws_db_instance.main.master_user_secret[0].secret_arn}:username::" },
    { name = "DB_PASSWORD", valueFrom = "${aws_db_instance.main.master_user_secret[0].secret_arn}:password::" },
    { name = "JWT_SIGNING_KEY", valueFrom = aws_secretsmanager_secret.app["jwt-signing-key"].arn },
    { name = "SPOTIFY_CLIENT_ID", valueFrom = aws_secretsmanager_secret.app["spotify-client-id"].arn },
    { name = "SPOTIFY_CLIENT_SECRET", valueFrom = aws_secretsmanager_secret.app["spotify-client-secret"].arn },
    { name = "SPOTIFY_TOKEN_ENC_KEY", valueFrom = aws_secretsmanager_secret.app["spotify-token-enc-key"].arn },
    { name = "TICKETMASTER_API_KEY", valueFrom = aws_secretsmanager_secret.app["ticketmaster-api-key"].arn },
  ]
}

resource "aws_ecs_task_definition" "api" {
  family                   = "${var.app_name_prefix}-api"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = tostring(var.api_cpu)
  memory                   = tostring(var.api_memory)
  execution_role_arn       = aws_iam_role.task_execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([{
    name      = "api"
    image     = local.api_image
    essential = true
    command   = ["serve"]
    portMappings = [{
      containerPort = 8080
      protocol      = "tcp"
    }]
    environment = local.api_env_vars
    secrets     = local.api_secrets
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.ecs["api"].name
        awslogs-region        = var.aws_region
        awslogs-stream-prefix = "api"
      }
    }
  }])

  lifecycle {
    # Plan 7's app pipeline updates the image post-apply via aws ecs register-task-definition.
    # Don't fight it on subsequent Terraform applies.
    ignore_changes = [container_definitions]
  }
}

resource "aws_ecs_service" "api" {
  name            = "${var.app_name_prefix}-api"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.api.arn
  # Rate limiting (internal/http/middleware) is in-process, not a shared store,
  # so each task enforces its own independent limit. Raising desired_count (or
  # adding autoscaling) multiplies every limit by the task count — pair that
  # change with moving the limiter to a distributed/shared backend first.
  desired_count = 1

  # Fargate Spot, like tei: ~70% cheaper. A Spot reclaim gives a 2-minute warning,
  # then ECS launches a replacement — with desired_count = 1 that's a brief outage,
  # and the in-process rate-limit buckets reset. Acceptable for current traffic.
  #
  # Switched in place via `aws ecs update-service --capacity-provider-strategy` BEFORE
  # this change was applied. Terraform would otherwise REPLACE the service (launch_type
  # → capacity_provider_strategy forces new), and a re-created service starts on
  # aws_ecs_task_definition.api.arn — the bootstrap revision in state, not the live one
  # the app pipeline registered (ignore_changes only covers updates). Any future change
  # that forces replacement needs the same treatment.
  capacity_provider_strategy {
    capacity_provider = "FARGATE_SPOT"
    weight            = 1
  }

  network_configuration {
    subnets          = aws_subnet.public[*].id
    security_groups  = [aws_security_group.api_task.id]
    assign_public_ip = true
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.api.arn
    container_name   = "api"
    container_port   = 8080
  }

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  health_check_grace_period_seconds  = 60

  lifecycle {
    ignore_changes = [task_definition]
  }

  depends_on = [aws_lb_listener.https]
}
