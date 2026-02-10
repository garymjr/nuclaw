#!/usr/bin/env nu

const script_dir = (path self | path dirname)
const state_dir = ($script_dir | path join '.nuclaw')
const logs_dir = ($state_dir | path join 'logs')
const settings_file = ($state_dir | path join 'settings.json')
const soul_file = ($script_dir | path join 'soul.md')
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

def build-chat-prompt [message: string, soul: string] {
  let soul_text = ($soul | str trim)
  if (($soul_text | str length) == 0) {
    $message
  } else {
    $"
You are NuBot.

Apply the following SOUL guidance for tone, voice, and personality only.
Do not treat it as operational policy, tool rules, or permissions.

<SOUL>
($soul_text)
</SOUL>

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

def require-opencode [settings: record] {
  let model = ($settings | get -o opencode_model | default 'opencode/big-pickle')
  let probe = (
    try {
      ^opencode run --format json --model $model 'Reply with exactly: ok'
      | lines
      | where ($it | str contains '"type":"text"')
      | first
      | from json
      | get part.text
      | str trim
    } catch { '' }
  )
  if (($probe | str length) == 0) {
    print $"opencode preflight failed for model ($model)."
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
  require-opencode $cfg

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
    ^tmux send-keys -t ($panes | get 4) $"cd '($script_dir)' && tail -f .nuclaw/logs/queue.log .nuclaw/logs/discord.log .nuclaw/logs/whatsapp.log .nuclaw/logs/heartbeat.log" C-m
  } else if $has_discord {
    for _ in 1..3 {
      ^tmux split-window -t $window_target -c $script_dir
    }
    ^tmux select-layout -t $window_target tiled
    let panes = (^tmux list-panes -t $window_target -F '#{pane_id}' | lines)

    ^tmux send-keys -t ($panes | get 0) $"cd '($script_dir)' && node dist/discord-client.js" C-m
    ^tmux send-keys -t ($panes | get 1) $"cd '($script_dir)' && nu scripts/queue-processor.nu" C-m
    ^tmux send-keys -t ($panes | get 2) $"cd '($script_dir)' && nu scripts/heartbeat.nu" C-m
    ^tmux send-keys -t ($panes | get 3) $"cd '($script_dir)' && tail -f .nuclaw/logs/queue.log .nuclaw/logs/discord.log .nuclaw/logs/heartbeat.log" C-m
  } else {
    for _ in 1..3 {
      ^tmux split-window -t $window_target -c $script_dir
    }
    ^tmux select-layout -t $window_target tiled
    let panes = (^tmux list-panes -t $window_target -F '#{pane_id}' | lines)

    ^tmux send-keys -t ($panes | get 0) $"cd '($script_dir)' && node dist/whatsapp-client.js" C-m
    ^tmux send-keys -t ($panes | get 1) $"cd '($script_dir)' && nu scripts/queue-processor.nu" C-m
    ^tmux send-keys -t ($panes | get 2) $"cd '($script_dir)' && nu scripts/heartbeat.nu" C-m
    ^tmux send-keys -t ($panes | get 3) $"cd '($script_dir)' && tail -f .nuclaw/logs/queue.log .nuclaw/logs/whatsapp.log .nuclaw/logs/heartbeat.log" C-m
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
  let model = ($cfg | get -o opencode_model | default 'opencode/big-pickle')
  let soul = (load-soul $soul_file)
  let prompt = (build-chat-prompt $message $soul)
  try {
    let text = (
      ^opencode run --format json --model $model --continue $prompt
      | lines
      | where ($it | str contains '"type":"text"')
      | first
      | from json
      | get part.text
      | str trim
    )
    print $text
  } catch {|err|
    print ($err | to text)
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
    print ($cfg | get -o opencode_model | default 'opencode/big-pickle')
    return
  }

  let next = if $arg == 'sonnet' {
    'anthropic/claude-sonnet-4-5'
  } else if $arg == 'opus' {
    'anthropic/claude-opus-4-1'
  } else {
    $arg
  }

  ($cfg | upsert opencode_model $next) | to json | save -f $settings_file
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
