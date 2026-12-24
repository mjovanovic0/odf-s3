#!/bin/bash
# Prints a kubeconfig for fake_kube.py on PORT, and on PORT + 1 with a self-signed certificate.
# usage: demo_kubeconfig.sh PORT
set -euo pipefail
echo "current-context: cluster-a"
echo "clusters:"
echo "- {name: plain, cluster: {server: 'http://localhost:$1'}}"
echo "- {name: tls, cluster: {server: 'https://localhost:$(($1 + 1))'}}"
echo "contexts:"
echo "- {name: cluster-a, context: {cluster: plain, user: jdoe}}"
echo "- {name: cluster-b, context: {cluster: tls, user: admin}}"
for user in expired noodf noroute nobody slow command; do echo "- {name: $user, context: {cluster: plain, user: $user}}"; done
echo "users:"
for user in jdoe admin expired noodf noroute nobody slow; do echo "- {name: $user, user: {token: $user}}"; done
echo "- name: command"
echo "  user: {exec: {apiVersion: client.authentication.k8s.io/v1, command: /bin/echo, args: ['{\"status\": {\"token\": \"admin\"}}']}}"
