#!/usr/bin/env python3
import os, pathlib, plistlib, subprocess
root = pathlib.Path(__file__).resolve().parent
label = 'com.rogan.for-ai-connector'
data = pathlib.Path.home() / 'Library/Containers/com.rogan.memosquare/Data/Library/Application Support/com.rogan.memosquare/Connector'
data.mkdir(parents=True, exist_ok=True, mode=0o700)
logs = pathlib.Path.home() / 'Library/Logs/ForAI'
logs.mkdir(parents=True, exist_ok=True, mode=0o700)
plist = pathlib.Path.home() / 'Library/LaunchAgents' / (label + '.plist')
config = {'Label': label, 'ProgramArguments': ['/opt/homebrew/bin/node', str(root/'bridge.cjs'), 'worker'],
          'WorkingDirectory': str(root.parent.parent), 'RunAtLoad': True, 'KeepAlive': {'SuccessfulExit': False},
          'ThrottleInterval': 60, 'StandardOutPath': str(logs/'worker.log'), 'StandardErrorPath': str(logs/'worker-error.log'),
          'EnvironmentVariables': {
              'PATH': '/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin',
              'FOR_AI_CONNECTOR_SYNC_ONLY_CHAT': '1',
              'FOR_AI_ONLY_CHAT_DATA_DIR': str(pathlib.Path.home() / '.my-codex')
          }}
with plist.open('wb') as f: plistlib.dump(config,f)
os.chmod(plist,0o600)
subprocess.run(['launchctl','bootout',f'gui/{os.getuid()}/{label}'],capture_output=True)
subprocess.run(['launchctl','bootstrap',f'gui/{os.getuid()}',str(plist)],check=True)
print('For AI worker registered; automatic execution remains off until pairing and enable.')
