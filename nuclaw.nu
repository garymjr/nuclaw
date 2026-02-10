#!/usr/bin/env nu

const script_dir = (path self | path dirname)
const state_dir = ($nu.home-path | path join '.nuclaw')
const logs_dir = ($state_dir | path join 'logs')
const settings_file = ($state_dir | path join 'settings.json')
const soul_file = ($state_dir | path join 'SOUL.md')
const agents_file = ($state_dir | path join 'AGENTS.md')
const session_name = 'nuclaw'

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
  mkdir ($state_dir | path join 'queue' 'incoming') ($state_dir | path join 'queue' 'processing') ($state_dir | path join 'queue' 'outgoing') ($state_dir | path join 'logs') ($state_dir | path join 'channels')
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

def start-daemon [] {
  ensure-runtime

  if ((^tmux has-session -t $session_name | complete).exit_code == 0) {
    print 'nuclaw session already running'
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
  require-pi $cfg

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

  ^tmux new-session -d -s $session_name -n nuclaw -c $script_dir
  let window_target = ($"($session_name):nuclaw")

  if ($has_discord and $has_whatsapp) {
    for _ in 1..4 {
      ^tmux split-window -t $window_target -c $script_dir
    }
    ^tmux select-layout -t $window_target tiled
    let panes = (^tmux list-panes -t $window_target -F '#{pane_id}' | lines)

    ^tmux send-keys -t ($panes | get 0) $"cd '($script_dir)' && node dist/whatsapp-client.js" C-m
    ^tmux send-keys -t ($panes | get 1) $"cd '($script_dir)' && node dist/discord-client.js" C-m
    ^tmux send-keys -t ($panes | get 2) $"cd '($script_dir)' && nu scripts/queue-processor.nu" C-m
    ^tmux send-keys -t ($panes | get 3) $"cd '($script_dir)' && nu scripts/heartbeat.nu" C-m
    ^tmux send-keys -t ($panes | get 4) $"cd '($script_dir)' && tail -f '($logs_dir | path join 'queue.log')' '($logs_dir | path join 'discord.log')' '($logs_dir | path join 'whatsapp.log')' '($logs_dir | path join 'heartbeat.log')'" C-m
  } else if $has_discord {
    for _ in 1..3 {
      ^tmux split-window -t $window_target -c $script_dir
    }
    ^tmux select-layout -t $window_target tiled
    let panes = (^tmux list-panes -t $window_target -F '#{pane_id}' | lines)

    ^tmux send-keys -t ($panes | get 0) $"cd '($script_dir)' && node dist/discord-client.js" C-m
    ^tmux send-keys -t ($panes | get 1) $"cd '($script_dir)' && nu scripts/queue-processor.nu" C-m
    ^tmux send-keys -t ($panes | get 2) $"cd '($script_dir)' && nu scripts/heartbeat.nu" C-m
    ^tmux send-keys -t ($panes | get 3) $"cd '($script_dir)' && tail -f '($logs_dir | path join 'queue.log')' '($logs_dir | path join 'discord.log')' '($logs_dir | path join 'heartbeat.log')'" C-m
  } else {
    for _ in 1..3 {
      ^tmux split-window -t $window_target -c $script_dir
    }
    ^tmux select-layout -t $window_target tiled
    let panes = (^tmux list-panes -t $window_target -F '#{pane_id}' | lines)

    ^tmux send-keys -t ($panes | get 0) $"cd '($script_dir)' && node dist/whatsapp-client.js" C-m
    ^tmux send-keys -t ($panes | get 1) $"cd '($script_dir)' && nu scripts/queue-processor.nu" C-m
    ^tmux send-keys -t ($panes | get 2) $"cd '($script_dir)' && nu scripts/heartbeat.nu" C-m
    ^tmux send-keys -t ($panes | get 3) $"cd '($script_dir)' && tail -f '($logs_dir | path join 'queue.log')' '($logs_dir | path join 'whatsapp.log')' '($logs_dir | path join 'heartbeat.log')'" C-m
  }

  print 'nuclaw started'
  print $"Attach: tmux attach -t ($session_name)"
}

def stop-daemon [] {
  if ((^tmux has-session -t $session_name | complete).exit_code == 0) {
    ^tmux kill-session -t $session_name
  }
  ^pkill -f 'dist/whatsapp-client.js' | complete | ignore
  ^pkill -f 'dist/discord-client.js' | complete | ignore
  ^pkill -f 'scripts/queue-processor.nu' | complete | ignore
  ^pkill -f 'scripts/heartbeat.nu' | complete | ignore
  print 'nuclaw stopped'
}

def status-daemon [] {
  print 'NuClaw Status'
  print '============='
  if ((^tmux has-session -t $session_name | complete).exit_code == 0) {
    print 'tmux: running'
  } else {
    print 'tmux: not running'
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
  let target = match ($which | default 'queue') {
    'queue' => ($logs_dir | path join 'queue.log')
    'discord' => ($logs_dir | path join 'discord.log')
    'whatsapp' => ($logs_dir | path join 'whatsapp.log')
    'heartbeat' => ($logs_dir | path join 'heartbeat.log')
    'daemon' => ($logs_dir | path join 'daemon.log')
    _ => ($logs_dir | path join 'queue.log')
  }
  ^tail -f $target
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
    'attach' => { ^tmux attach -t $session_name }
    _ => {
      print 'NuClaw commands: start|stop|restart|status|setup|send|reset|logs|model|channels|attach'
    }
  }
}
