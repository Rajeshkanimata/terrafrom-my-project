// Terraform configuration: basic AWS infra for the provided architecture diagram
// Customize variables below (AMIs, domain name, passwords, keys, etc.) before applying.

terraform {
  required_version = ">= 1.0.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 4.0"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

########################
# VARIABLES
########################
variable "aws_region" { default = "us-east-1" }
variable "vpc_cidr" { default = "10.0.0.0/16" }
variable "public_subnets" { default = ["10.0.1.0/24","10.0.2.0/24"] }
variable "private_subnets" { default = ["10.0.11.0/24","10.0.12.0/24"] }
variable "key_name" { description = "EC2 key pair name" }
variable "instance_type" { default = "t3.micro" }
variable "web_ami" { description = "AMI for web/app servers (Linux)", default = "ami-0c94855ba95c71c99" }
variable "asg_desired_capacity" { default = 2 }
variable "db_username" { default = "dbadmin" }
variable "db_password" { description = "RDS master password", sensitive = true }
variable "domain_name" { description = "Route53 domain name (hosted zone) -- leave blank to skip" , default = "" }

########################
# NETWORK (VPC, subnets, IGW, NAT)
########################
resource "aws_vpc" "main" {
  cidr_block = var.vpc_cidr
  tags = { Name = "webapp-vpc" }
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id
  tags = { Name = "webapp-igw" }
}

resource "aws_subnet" "public" {
  for_each = toset(var.public_subnets)
  vpc_id            = aws_vpc.main.id
  cidr_block        = each.key
  map_public_ip_on_launch = true
  availability_zone = element(data.aws_availability_zones.az.names, index(var.public_subnets, each.key))
  tags = { Name = "public-${each.key}" }
}

resource "aws_subnet" "private" {
  for_each = toset(var.private_subnets)
  vpc_id            = aws_vpc.main.id
  cidr_block        = each.key
  availability_zone = element(data.aws_availability_zones.az.names, index(var.private_subnets, each.key))
  tags = { Name = "private-${each.key}" }
}

data "aws_availability_zones" "az" {}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
  tags = { Name = "public-rt" }
}

resource "aws_route_table_association" "pub_assoc" {
  for_each = aws_subnet.public
  subnet_id      = each.value.id
  route_table_id = aws_route_table.public.id
}

########################
# SECURITY GROUPS
########################
resource "aws_security_group" "alb_sg" {
  name   = "alb-sg"
  vpc_id = aws_vpc.main.id
  description = "Allow HTTP/HTTPS from internet"
  ingress {
    description = "HTTP"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  ingress {
    description = "HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "ec2_sg" {
  name   = "ec2-app-sg"
  vpc_id = aws_vpc.main.id
  description = "Allow traffic from ALB and outbound to DB/Cache/S3"
  ingress {
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.alb_sg.id]
  }
  ingress {
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
    description     = "SSH - change for security"
  }
  egress { from_port = 0; to_port = 0; protocol = "-1"; cidr_blocks = ["0.0.0.0/0"] }
}

resource "aws_security_group" "rds_sg" {
  name   = "rds-sg"
  vpc_id = aws_vpc.main.id
  ingress {
    from_port       = 3306
    to_port         = 3306
    protocol        = "tcp"
    security_groups = [aws_security_group.ec2_sg.id]
  }
  egress { from_port = 0; to_port = 0; protocol = "-1"; cidr_blocks = ["0.0.0.0/0"] }
}

resource "aws_security_group" "elasticache_sg" {
  name   = "elasticache-sg"
  vpc_id = aws_vpc.main.id
  ingress {
    from_port       = 6379
    to_port         = 6379
    protocol        = "tcp"
    security_groups = [aws_security_group.ec2_sg.id]
  }
  egress { from_port = 0; to_port = 0; protocol = "-1"; cidr_blocks = ["0.0.0.0/0"] }
}

########################
# APPLICATION LOAD BALANCER
########################
resource "aws_lb" "alb" {
  name               = "webapp-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb_sg.id]
  subnets            = [for s in aws_subnet.public : s.id]
  tags = { Name = "webapp-alb" }
}

resource "aws_lb_target_group" "tg" {
  name     = "webapp-tg"
  port     = 80
  protocol = "HTTP"
  vpc_id   = aws_vpc.main.id
  health_check {
    path                = "/"
    protocol            = "HTTP"
    matcher             = "200-399"
    interval            = 30
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "listener_http" {
  load_balancer_arn = aws_lb.alb.arn
  port              = 80
  protocol          = "HTTP"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.tg.arn
  }
}

########################
# LAUNCH TEMPLATE and AUTO SCALING GROUP
########################
resource "aws_launch_template" "web_lt" {
  name_prefix   = "webapp-lt-"
  image_id      = var.web_ami
  instance_type = var.instance_type
  key_name      = var.key_name

  network_interfaces {
    security_groups = [aws_security_group.ec2_sg.id]
    associate_public_ip_address = true
  }

  user_data = base64encode(<<-EOF
              #!/bin/bash
              yum update -y || apt-get update -y
              # Install nginx or your app runtime here
              yum install -y nginx || true
              systemctl enable nginx
              systemctl start nginx
              echo "<html><body><h1>Hello from web node</h1></body></html>" > /usr/share/nginx/html/index.html
              EOF
  )
}

resource "aws_autoscaling_group" "web_asg" {
  name                      = "webapp-asg"
  max_size                  = 4
  min_size                  = 1
  desired_capacity          = var.asg_desired_capacity
  vpc_zone_identifier       = [for s in aws_subnet.private : s.id]
  launch_template {
    id      = aws_launch_template.web_lt.id
    version = "$Latest"
  }
  target_group_arns = [aws_lb_target_group.tg.arn]
  health_check_type = "ELB"
  tag {
    key                 = "Name"
    value               = "webapp-instance"
    propagate_at_launch = true
  }
}

########################
# S3 + CloudFront for static media
########################
resource "aws_s3_bucket" "media" {
  bucket = "media-yourapp-${random_id.bucket_id.hex}"
  acl    = "public-read" // for website hosting — consider restricting
  force_destroy = true
  tags = { Name = "media-bucket" }
}

resource "random_id" "bucket_id" { byte_length = 4 }

resource "aws_cloudfront_origin_access_identity" "oai" {
  comment = "OAI for media bucket"
}

resource "aws_cloudfront_distribution" "cdn" {
  origin {
    domain_name = aws_s3_bucket.media.bucket_regional_domain_name
    origin_id   = "S3-media-origin"
    s3_origin_config {
      origin_access_identity = aws_cloudfront_origin_access_identity.oai.cloudfront_access_identity_path
    }
  }

  enabled = true
  is_ipv6_enabled = true
  default_cache_behavior {
    allowed_methods  = ["GET","HEAD"]
    cached_methods   = ["GET","HEAD"]
    target_origin_id = "S3-media-origin"
    viewer_protocol_policy = "redirect-to-https"
    forwarded_values { query_string = false }
    min_ttl     = 0
    default_ttl = 3600
    max_ttl     = 86400
  }
  restrictions { geo_restriction { restriction_type = "none" } }
  viewer_certificate { cloudfront_default_certificate = true }
}

########################
# RDS (MySQL) - single AZ for simplicity
########################
resource "aws_db_subnet_group" "db_subnets" {
  name       = "db-subnet-group"
  subnet_ids = [for s in aws_subnet.private : s.id]
}

resource "aws_db_instance" "appdb" {
  identifier = "webapp-db"
  engine     = "mysql"
  instance_class = "db.t3.micro"
  allocated_storage = 20
  username   = var.db_username
  password   = var.db_password
  skip_final_snapshot = true
  db_subnet_group_name = aws_db_subnet_group.db_subnets.name
  vpc_security_group_ids = [aws_security_group.rds_sg.id]
  publicly_accessible = false
  multi_az = false
  tags = { Name = "webapp-rds" }
}

########################
# ElastiCache (Redis) small cluster
########################
resource "aws_elasticache_subnet_group" "cache_subnet_group" {
  name       = "cache-subnet-group"
  subnet_ids = [for s in aws_subnet.private : s.id]
}

resource "aws_elasticache_cluster" "redis" {
  cluster_id           = "webapp-redis"
  engine               = "redis"
  node_type            = "cache.t3.micro"
  num_cache_nodes      = 1
  parameter_group_name = "default.redis6.x"
  subnet_group_name    = aws_elasticache_subnet_group.cache_subnet_group.name
  security_group_ids   = [aws_security_group.elasticache_sg.id]
}

########################
# DynamoDB table (for NoSQL data)
########################
resource "aws_dynamodb_table" "app_table" {
  name         = "webapp-table"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"
  attribute {
    name = "pk"
    type = "S"
  }
  tags = { Name = "webapp-dynamodb" }
}

########################
# SNS topic + CloudWatch alarm example
########################
resource "aws_sns_topic" "alerts" {
  name = "webapp-alerts"
}

resource "aws_cloudwatch_metric_alarm" "high_cpu" {
  alarm_name          = "webapp-high-cpu"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "CPUUtilization"
  namespace           = "AWS/EC2"
  period              = 300
  statistic           = "Average"
  threshold           = 80
  alarm_description   = "CPU > 80%"
  dimensions = {
    AutoScalingGroupName = aws_autoscaling_group.web_asg.name
  }
  alarm_actions = [aws_sns_topic.alerts.arn]
}

########################
# SES: create an identity (note: domain verification needs DNS changes by you)
########################
resource "aws_ses_domain_identity" "mail_domain" {
  count = var.domain_name == "" ? 0 : 1
  domain = var.domain_name
}

########################
# Route53 record (optional) to point domain to ALB
########################
resource "aws_route53_record" "www" {
  count = var.domain_name == "" ? 0 : 1
  zone_id = data.aws_route53_zone.selected.zone_id
  name    = "www.${var.domain_name}"
  type    = "A"
  alias {
    name                   = aws_lb.alb.dns_name
    zone_id                = aws_lb.alb.zone_id
    evaluate_target_health = true
  }
}

data "aws_route53_zone" "selected" {
  count = var.domain_name == "" ? 0 : 1
  name  = var.domain_name
  private_zone = false
}

########################
# Outputs
########################
output "alb_dns" {
  value = aws_lb.alb.dns_name
}

output "s3_bucket" {
  value = aws_s3_bucket.media.bucket
}

output "cloudfront" {
  value = aws_cloudfront_distribution.cdn.domain_name
}

output "rds_endpoint" {
  value = aws_db_instance.appdb.address
}

output "redis_endpoint" {
  value = aws_elasticache_cluster.redis.cache_nodes[0].address
}

// End of file
