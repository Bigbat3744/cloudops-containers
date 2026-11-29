variable "region" {
  type    = string
  default = "eu-west-2"
}

variable "image_tag" {
  type    = string
  default = "0.1.2"
}

variable "desired_count" {
  type    = number
  default = 2
}

variable "allowed_cidr" {
  type        = string
  description = "185.253.163.22/32"
}
