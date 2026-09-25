## Fire this cpmmand while testing the workflow 5 for the manual testing in the terminal


python -c "
import time, hmac, hashlib, urllib.parse, requests, json

signing_secret = 'YOUR_SLACK_SIGNING_SECRET_HERE'
url = 'https://frostily-science-degrading.ngrok-free.dev/webhook-test/slack-interactions'

slack_payload = {
    'actions': [{'action_id': 'approve_evidence', 'value': 1}],
    'user': {'username': 'devraj'},
    'channel': {'id': 'C0C2YN77S2X'},
    'message': {'ts': '1789992204.773579'}
}

# Slack sends interactive payloads urlencoded under 'payload'
raw_body = 'payload=' + urllib.parse.quote_plus(json.dumps(slack_payload))
timestamp = str(int(time.time()))
sig_basestring = f'v0:{timestamp}:{raw_body}'

computed_sig = 'v0=' + hmac.new(
    signing_secret.encode('utf-8'),
    sig_basestring.encode('utf-8'),
    hashlib.sha256
).hexdigest()

headers = {
    'Content-Type': 'application/x-www-form-urlencoded',
    'x-slack-request-timestamp': timestamp,
    'x-slack-signature': computed_sig
}

res = requests.post(url, data=raw_body, headers=headers)
print('HTTP Status:', res.status_code)
print('Response:', res.text)
"