"""Run with the website's manage.py shell on the server. Never prints secrets."""
import requests
from django.conf import settings

key = getattr(settings, 'OPENAI_API_KEY', '')
proxy = getattr(settings, 'OPENAI_PROXY_URL', '')
print('AI_PROXY_ENABLED:', bool(getattr(settings, 'AI_PROXY_ENABLED', False)))
print('OPENAI_API_KEY configured:', bool(key))
print('OPENAI_PROXY_URL configured:', bool(proxy))
if not key:
    print('Configure the server API key before retrying.')
else:
    try:
        response = requests.get(
            'https://api.openai.com/v1/models',
            headers={'Authorization': f'Bearer {key}'},
            proxies={'http': proxy, 'https': proxy} if proxy else None,
            timeout=(10, 30),
        )
        print('OpenAI HTTP status:', response.status_code)
        print('OpenAI request ID:', response.headers.get('x-request-id', 'absent'))
        print('No chat completion was requested.')
    except requests.RequestException as error:
        # Exception strings can contain proxy usernames and passwords.
        print('Network failure class:', type(error).__name__)
