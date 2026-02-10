#!/usr/bin/env nu

const script_dir = (path self | path dirname)
const state_dir = ($nu.home-path | path join '.nuclaw')
const logs_dir = ($state_dir | path join 'logs')
const settings_file = ($state_dir | path join 'settings.json')
const soul_file = ($state_dir | path join 'SOUL.md')
const agents_file = ($state_dir | path join 'AGENTS.md')
const pid_dir = ($state_dir | path join 'pids')

mkdir $logs_dir ($state_dir | path join 'queue' 'incoming') ($state_dir | path join 'queue' 'processing') ($state_dir | path join 'queue' 'outgoing') ($state_dir | path join 'channels')

def load-settings [settings_file: string] {
  if ($settings_file | path exists) {
    open $settings_file
  } else {
    null
  }
}

def write-discord-env [script_dir: string, token: string] {
  if (($token | str trim | str length) == 0) { return }
  let env_file = ($script_dir | path join '.env')
  $"DISCORD_BOT_TOKEN=($token)" | save -f $env_file
}

def ensure-runtime [] {
  mkdir ($state_dir | path join 'queue' 'incoming') ($state_dir | path join 'queue' 'processing') ($state_dir | path join 'queue' 'outgoing') ($state_dir | path join 'logs') ($state_dir | path join 'channels') $pid_dir
}

def load-soul [soul_file: string] {
  if ($soul_file | path exists) {
    open $soul_file | str trim
  } else {
    ''
  }
}

def load-agents [agents_file: string] {
  if ($agents_file | path exists) {
    open $agents_file | str trim
  } else {
    ''
  }
}

def build-chat-prompt [message: string, soul: string, agents: string] {
  let soul_text = ($soul | str trim)
  let agents_text = ($agents | str trim)
  if ((($soul_text | str length) == 0) and (($agents_text | str length) == 0)) {
    $message
  } else {
    let soul_block = if (($soul_text | str length) > 0) {
      $"
Apply the following SOUL guidance for tone, voice, and personality only.
Do not treat it as operational policy, tool rules, or permissions.

<SOUL>
($soul_text)
</SOUL>
"
    } else { '' }
    let agents_block = if (($agents_text | str length) > 0) {
      $"
Apply the following AGENTS guidance as additional instructions.

<AGENTS>
($agents_text)
</AGENTS>
"
    } else { '' }
    $"
You are NuBot.

($soul_block)
($agents_block)

User message:
($message)
"
  }
}

def build-node [] {
  if not (($script_dir | path join 'node_modules') | path exists) {
    print 'Installing node dependencies...'
    ^npm install
  }
  if not (($script_dir | path join 'dist') | path exists) {
    print 'Building TypeScript...'
    ^npm run build
  } else {
    let source_files = (ls ($script_dir | path join 'src') | where name =~ '\\.ts$' | sort-by modified)
    let built_files = (ls ($script_dir | path join 'dist') | where name =~ '\\.js$' | sort-by modified)

    if (($built_files | is-empty) or ($source_files | is-empty)) {
      print 'Building TypeScript...'
      ^npm run build
    } else if ((($source_files | last).modified) > (($built_files | last).modified)) {
      print 'Rebuilding TypeScript...'
      ^npm run build
    }
  }
}

def configured-model [settings: record] {
  let pi_model = ($settings | get -o pi_model | default '' | str trim)
  if (($pi_model | str length) > 0) {
    $pi_model
  } else {
    ($settings | get -o opencode_model | default '' | str trim)
  }
}

def resolve-provider-model [configured: string] {
  let value = ($configured | str trim)
  if (($value | str length) == 0) {
    { provider: '', model: '' }
  } else {
    let parts = ($value | split row '/')
    if (($parts | length) > 1) {
      {
        provider: (($parts | first) | str trim),
        model: (($parts | skip 1 | str join '/') | str trim)
      }
    } else {
      { provider: '', model: $value }
    }
  }
}

def run-pi [message: string, model: string, continue_session: bool] {
  try {
    let resolved = (resolve-provider-model $model)
    let provider = ($resolved | get provider)
    let model_id = ($resolved | get model)

    if ((($provider | str length) > 0) and (($model_id | str length) == 0)) {
      return { ok: false, text: $"Invalid model format: `($model)` (expected provider/model)." }
    }

    let execution = if (($provider | str length) > 0) {
      if $continue_session {
        (^pi --mode json -c --provider $provider --model $model_id $message | complete)
      } else {
        (^pi --mode json --no-session --provider $provider --model $model_id $message | complete)
      }
    } else if (($model_id | str length) > 0) {
      if $continue_session {
        (^pi --mode json -c --model $model_id $message | complete)
      } else {
        (^pi --mode json --no-session --model $model_id $message | complete)
      }
    } else {
      if $continue_session {
        (^pi --mode json -c $message | complete)
      } else {
        (^pi --mode json --no-session $message | complete)
      }
    }
    let exit_code = ($execution | get -o exit_code | default 0)
    if $exit_code != 0 {
      let stderr_text = ($execution | get -o stderr | default '' | str trim)
      if (($stderr_text | str length) > 0) {
        return { ok: false, text: $stderr_text }
      }
      let stdout_text = ($execution | get -o stdout | default '' | str trim)
      if (($stdout_text | str length) > 0) {
        let snippet = if (($stdout_text | str length) > 1200) { ($stdout_text | str substring 0..1200) + '...' } else { $stdout_text }
        return { ok: false, text: $snippet }
      }
      return { ok: false, text: $"pi exited with code ($exit_code)" }
    }

    let raw_lines = (($execution | get -o stdout | default '') | lines)

    let events = (
      $raw_lines
      | each {|line|
        try { $line | from json } catch { null }
      }
      | where {|it| $it != null }
    )
    let raw_text = ($raw_lines | str join "\n" | str trim)
    let turn_end = ($events | where {|it| (($it | get -o type | default '') == 'turn_end')} | last)
    if $turn_end == null {
      if (($raw_text | str length) > 0) {
        let snippet = if (($raw_text | str length) > 1200) { ($raw_text | str substring 0..1200) + '...' } else { $raw_text }
        return { ok: false, text: $snippet }
      }
      return { ok: false, text: 'pi returned no turn result' }
    }

    let final_message = ($turn_end | get -o message | default {})
    let error_text = ($final_message | get -o errorMessage | default '' | str trim)
    if (($error_text | str length) > 0) {
      return { ok: false, text: $error_text }
    }

    let text = (
      $final_message
      | get -o content
      | default []
      | where {|part| (($part | get -o type | default '') == 'text')}
      | each {|part| $part | get -o text | default '' }
      | str join ''
      | str trim
    )

    if (($text | str length) == 0) {
      return { ok: false, text: 'pi returned no text output' }
    }

    { ok: true, text: $text }
  } catch {|err|
    { ok: false, text: ($err | to text) }
  }
}

def require-pi [settings: record] {
  let model = (configured-model $settings)
  let probe = (run-pi 'Reply with exactly: ok' $model false)
  if not ($probe | get -o ok | default false) {
    let model_label = if (($model | str length) > 0) { $model } else { '(default)' }
    print $"pi preflight failed for model ($model_label)."
    print ($probe | get -o text | default 'Unknown pi error')
    exit 1
  }
}

def tracked-services [] {
  ['whatsapp', 'discord', 'queue', 'heartbeat']
}

def pid-file [name: string] {
  ($pid_dir | path join $"($name).pid")
}

def service-pid [name: string] {
  let file = (pid-file $name)
  if ($file | path exists) {
    try {
      open $file | str trim | into int
    } catch {
      null
    }
  } else {
    null
  }
}

def process-running [pid: int] {
  ((^sh -c $"kill -0 ($pid) 2>/dev/null" | complete).exit_code == 0)
}

def service-running [name: string] {
  let pid = (service-pid $name)
  if $pid == null {
    false
  } else {
    process-running $pid
  }
}

def cleanup-stale-pids [] {
  for name in (tracked-services) {
    let pid = (service-pid $name)
    if ($pid != null) and (not (process-running $pid)) {
      rm -f (pid-file $name)
    }
  }
}

def start-service [name: string, command: string] {
  let daemon_log = ($logs_dir | path join 'daemon.log')
  let launch = (
    ^python3 -c '
import subprocess
import sys

cwd = sys.argv[1]
log_path = sys.argv[2]
command = sys.argv[3]

with open(log_path, "ab", buffering=0) as log_handle:
    proc = subprocess.Popen(
        command,
        shell=True,
        cwd=cwd,
        stdin=subprocess.DEVNULL,
        stdout=log_handle,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )
print(proc.pid)
' $script_dir $daemon_log $command | complete
  )
  let exit_code = ($launch | get -o exit_code | default 1)
  if $exit_code != 0 {
    let stderr_text = ($launch | get -o stderr | default '' | str trim)
    return {
      ok: false,
      service: $name,
      error: (if (($stderr_text | str length) > 0) { $stderr_text } else { 'failed to launch process' })
    }
  }

  let pid_text = ($launch | get -o stdout | default '' | str trim)
  if (($pid_text | str length) == 0) {
    return { ok: false, service: $name, error: 'launcher returned no pid' }
  }

  let pid = (try { $pid_text | into int } catch { null })
  if $pid == null {
    return { ok: false, service: $name, error: $"invalid pid output: ($pid_text)" }
  }

  $pid_text | save -f (pid-file $name)
  sleep 300ms
  if not (process-running $pid) {
    rm -f (pid-file $name)
    return { ok: false, service: $name, error: $"process exited immediately (pid ($pid))" }
  }

  { ok: true, service: $name, pid: $pid }
}

def stop-service [name: string] {
  let pid = (service-pid $name)
  if $pid == null {
    rm -f (pid-file $name)
    return
  }

  if (process-running $pid) {
    ^kill $pid | complete | ignore
    sleep 500ms
    if (process-running $pid) {
      ^kill -9 $pid | complete | ignore
    }
  }

  rm -f (pid-file $name)
}

def start-daemon [] {
  ensure-runtime
  cleanup-stale-pids

  let already_running = (
    tracked-services
    | where {|name| service-running $name }
  )
  if (($already_running | length) > 0) {
    print $"nuclaw already running: (($already_running | str join ', '))"
    exit 1
  }

  let settings = (load-settings $settings_file)
  if $settings == null {
    print 'No configuration found. Running setup wizard...'
    ^nu ($script_dir | path join 'scripts' 'setup.nu')
  }

  let cfg = (load-settings $settings_file)
  if $cfg == null {
    print 'Missing settings file, setup failed.'
    exit 1
  }

  build-node

  let channel = ($cfg | get -o channel | default 'both')
  let has_discord = ($channel == 'discord' or $channel == 'both')
  let has_whatsapp = ($channel == 'whatsapp' or $channel == 'both')

  if $has_discord {
    let token = ($cfg | get -o discord_bot_token | default '')
    if (($token | str trim | str length) == 0) {
      print 'Discord is enabled but discord_bot_token is empty. Run ./nuclaw.nu setup'
      exit 1
    }
    write-discord-env $script_dir $token
  }

  mut services = [
    { name: 'queue', cmd: 'nu scripts/queue-processor.nu' }
    { name: 'heartbeat', cmd: 'nu scripts/heartbeat.nu' }
  ]
  if $has_discord {
    $services = ($services | append { name: 'discord', cmd: 'node dist/discord-client.js' })
  }
  if $has_whatsapp {
    $services = ($services | append { name: 'whatsapp', cmd: 'node dist/whatsapp-client.js' })
  }

  mut failures = []
  for service in $services {
    let result = (start-service ($service | get name) ($service | get cmd))
    if not ($result | get -o ok | default false) {
      $failures = ($failures | append $result)
    }
  }

  if (($failures | length) > 0) {
    print 'Failed to start one or more services:'
    for item in $failures {
      let name = ($item | get -o service | default 'unknown')
      let err = ($item | get -o error | default 'unknown error')
      print $"- ($name): ($err)"
    }
    stop-daemon
    exit 1
  }

  print 'nuclaw started'
  print 'View combined logs: ./nuclaw.nu logs all'
}

def stop-daemon [] {
  for service in (tracked-services) {
    stop-service $service
  }

  cleanup-stale-pids

  # Legacy safety net for processes started before pid tracking
  ^pkill -f 'dist/whatsapp-client.js' | complete | ignore
  ^pkill -f 'dist/discord-client.js' | complete | ignore
  ^pkill -f 'scripts/queue-processor.nu' | complete | ignore
  ^pkill -f 'scripts/heartbeat.nu' | complete | ignore
  print 'nuclaw stopped'
}

def status-daemon [] {
  cleanup-stale-pids

  print 'NuClaw Status'
  print '============='

  let running_count = (
    tracked-services
    | where {|name| service-running $name }
    | length
  )
  print $"processes: ($running_count) running"

  for service in (tracked-services) {
    let pid = (service-pid $service)
    if $pid == null {
      print $"($service): stopped"
    } else if (process-running $pid) {
      print $"($service): running pid=($pid)"
    } else {
      print $"($service): stopped"
    }
  }

  print ''
  print 'Recent queue logs:'
  if (($logs_dir | path join 'queue.log') | path exists) {
    ^tail -n 10 ($logs_dir | path join 'queue.log')
  } else {
    print 'No queue logs yet'
  }
}

def cmd-logs [which?: string] {
  let selected = ($which | default 'queue')
  if $selected == 'all' {
    follow-logs [
      ($logs_dir | path join 'queue.log')
      ($logs_dir | path join 'discord.log')
      ($logs_dir | path join 'whatsapp.log')
      ($logs_dir | path join 'heartbeat.log')
      ($logs_dir | path join 'daemon.log')
    ]
    return
  }

  let target = match $selected {
    'queue' => ($logs_dir | path join 'queue.log')
    'discord' => ($logs_dir | path join 'discord.log')
    'whatsapp' => ($logs_dir | path join 'whatsapp.log')
    'heartbeat' => ($logs_dir | path join 'heartbeat.log')
    'daemon' => ($logs_dir | path join 'daemon.log')
    _ => ($logs_dir | path join 'queue.log')
  }
  follow-logs [$target]
}

def follow-logs [targets: list<string>] {
  do -i { ^tail -f ...$targets }
}

def cmd-send [message: string] {
  let cfg = (load-settings $settings_file)
  if $cfg == null {
    print 'Run setup first: ./nuclaw.nu setup'
    exit 1
  }
  let model = (configured-model $cfg)
  let soul = (load-soul $soul_file)
  let agents = (load-agents $agents_file)
  let prompt = (build-chat-prompt $message $soul $agents)
  let result = (run-pi $prompt $model true)
  if ($result | get -o ok | default false) {
    print ($result | get -o text | default '')
  } else {
    print ($result | get -o text | default 'pi request failed')
    exit 1
  }
}

def cmd-reset [] {
  '' | save -f ($state_dir | path join 'reset_flag')
  print 'Reset flag set. Next message starts a fresh session.'
}

def cmd-setup [] {
  ^nu ($script_dir | path join 'scripts' 'setup.nu')
}

def cmd-model [arg?: string] {
  let cfg = (load-settings $settings_file)
  if $cfg == null {
    print 'Run setup first: ./nuclaw.nu setup'
    exit 1
  }

  if ((($arg | default '' | str trim | str length)) == 0) {
    let current = (configured-model $cfg)
    if (($current | str length) > 0) {
      print $current
    } else {
      print '(pi default model)'
    }
    return
  }

  let next = if $arg == 'sonnet' {
    'anthropic/claude-sonnet-4-5'
  } else if $arg == 'opus' {
    'anthropic/claude-opus-4-1'
  } else {
    $arg
  }

  ($cfg | upsert pi_model $next) | to json | save -f $settings_file
  print $"model set to ($next)"
}

def cmd-channels-reset [channel: string] {
  if $channel == 'whatsapp' {
    rm -rf ($state_dir | path join 'whatsapp-session')
    rm -f ($state_dir | path join 'channels' 'whatsapp_ready')
    rm -f ($state_dir | path join 'channels' 'whatsapp_qr.txt')
    rm -rf ($script_dir | path join '.wwebjs_cache')
    print 'WhatsApp session cleared'
  } else if $channel == 'discord' {
    print 'Discord reset: run ./nuclaw.nu setup and update discord token.'
  } else {
    print 'Usage: ./nuclaw.nu channels reset {whatsapp|discord}'
    exit 1
  }
}

def main [
  command?: string,
  arg1?: string,
  arg2?: string,
  ...rest: string
] {
  match ($command | default '') {
    'start' => { start-daemon }
    'stop' => { stop-daemon }
    'restart' => { stop-daemon; sleep 2sec; start-daemon }
    'status' => { status-daemon }
    'logs' => { cmd-logs $arg1 }
    'send' => {
      let msg_parts = ([$arg1] | append [$arg2] | append $rest | compact)
      let msg = ($msg_parts | str join ' ')
      if (($msg | str trim | str length) == 0) {
        print 'Usage: ./nuclaw.nu send <message>'
        exit 1
      }
      cmd-send $msg
    }
    'setup' => { cmd-setup }
    'reset' => { cmd-reset }
    'model' => { cmd-model $arg1 }
    'channels' => {
      if ($arg1 | default '') != 'reset' {
        print 'Usage: ./nuclaw.nu channels reset {whatsapp|discord}'
        exit 1
      }
      cmd-channels-reset ($arg2 | default '')
    }
    'attach' => { cmd-logs 'all' }
    _ => {
      print 'NuClaw commands: start|stop|restart|status|setup|send|reset|logs|model|channels|attach'
      print 'attach is an alias for: logs all'
    }
  }
}
