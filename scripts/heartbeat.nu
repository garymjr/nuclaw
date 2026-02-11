#!/usr/bin/env nu

const script_dir = (path self | path dirname | path dirname)
const state_dir = ($nu.home-path | path join '.nuclaw')
const settings_file = ($state_dir | path join 'settings.json')
const heartbeat_file = ($state_dir | path join 'heartbeat.md')
const queue_incoming = ($state_dir | path join 'queue' 'incoming')
const queue_outgoing = ($state_dir | path join 'queue' 'outgoing')
const log_file = ($state_dir | path join 'logs' 'heartbeat.log')

mkdir $queue_incoming $queue_outgoing ($state_dir | path join 'logs')

def log [message: string, log_file: string] {
  let ts = (date now | date to-timezone UTC | format date '%Y-%m-%dT%H:%M:%S%.3fZ')
  let row = $"[($ts)] [INFO] ($message)"
  print $row
  ($row + "\n") | save --append $log_file
}

let interval = if ($settings_file | path exists) {
  (open $settings_file | get -o heartbeat_interval | default 500)
} else {
  500
}

log $"Heartbeat started interval ($interval) sec" $log_file

loop {
  sleep ($"($interval)sec" | into duration)
  log 'Heartbeat check...' $log_file

  let prompt = if ($heartbeat_file | path exists) {
    open $heartbeat_file | str trim
  } else {
    'Quick status check: Any pending tasks? Keep response brief.'
  }

  let now_ms = (((date now | into int) / 1_000_000) | into int)
  let msg_id = $"heartbeat_($now_ms)"

  {
    channel: 'heartbeat',
    sender: 'System',
    senderId: 'heartbeat',
    message: $prompt,
    timestamp: $now_ms,
    messageId: $msg_id
  } | to json | save -f ($queue_incoming | path join $"($msg_id).json")

  log $"Heartbeat queued: ($msg_id)" $log_file

  sleep 10sec
  let out_file = ($queue_outgoing | path join $"($msg_id).json")
  if ($out_file | path exists) {
    try {
      let resp = (open $out_file | get -o message | default '')
      if (($resp | str trim | str length) > 0) {
        log $"Response: ($resp | str substring 0..(if ($resp | str length) > 100 { 100 } else { ($resp | str length) }))" $log_file
      }
      rm -f $out_file
    } catch {|err|
      log $"Heartbeat response parse error: ($err)" $log_file
    }
  }
}
