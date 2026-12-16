resource "aws_elasticache_subnet_group" "cart" {
  name       = "bedrock-cache-subnets"
  subnet_ids = [aws_subnet.private_a.id, aws_subnet.private_b.id]
}

resource "aws_security_group" "cart_redis" {
  name        = "bedrock-cache-sg"
  description = "Allow Redis inbound from VPC CIDR only"
  vpc_id      = aws_vpc.bedrock.id

  ingress {
    from_port   = 6379
    to_port     = 6379
    protocol    = "tcp"
    cidr_blocks = ["10.0.0.0/16"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "bedrock-cache-sg"
  }
}

resource "aws_elasticache_cluster" "cart_redis" {
  cluster_id           = "bedrock-cart-redis"
  engine               = "redis"
  node_type            = "cache.t4g.micro"
  num_cache_nodes      = 1
  parameter_group_name = "default.redis7"
  subnet_group_name    = aws_elasticache_subnet_group.cart.name
  security_group_ids   = [aws_security_group.cart_redis.id]
}
