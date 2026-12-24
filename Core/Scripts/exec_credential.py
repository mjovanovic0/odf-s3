"""Credential command for the milestone 0 check: hands over the client certificate of another kubeconfig.

usage: exec_credential.py OC KUBECONFIG CONTEXT
"""
import base64, json, os, subprocess, sys

assert json.loads(os.environ["KUBERNETES_EXEC_INFO"])["kind"] == "ExecCredential"
view = json.loads(subprocess.run(
    [sys.argv[1], f"--kubeconfig={sys.argv[2]}", f"--context={sys.argv[3]}", "config", "view", "--raw", "--minify", "-o", "json"],
    capture_output=True, check=True).stdout)
user = view["users"][0]["user"]
decode = lambda field: base64.b64decode(user[field]).decode()
print(json.dumps({"apiVersion": "client.authentication.k8s.io/v1", "kind": "ExecCredential", "status": {
    "clientCertificateData": decode("client-certificate-data"), "clientKeyData": decode("client-key-data")}}))
