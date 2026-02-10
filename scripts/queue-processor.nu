#!/usr/bin/env nu

const script_dir = (path self | path dirname | path dirname)
const state_dir = ($script_dir | path join '.nuclaw')
const queue_incoming = ($state_dir | path join 'queue' 'incoming')
const queue_processing = ($state_dir | path join 'queue' 'processing')
const queue_outgoing = ($state_dir | path join 'queue' 'outgoing')
const log_file = ($state_dir | path join 'logs' 'queue.log')
const reset_flag = ($state_dir | path join 'reset_flag')
const settings_file = ($state_dir | path join 'settings.json')

mkdir $queue_incoming $queue_processing $queue_outgoing ($state_dir | path join 'logs')

def log [level: string, message: string, log_file: string] {
  let ts = (date now | format date '%Y-%m-%dT%H:%M:%S%.3f%z')
  let row = $"[($ts)] [($level)] ($message)"
  print $row
  ($row + "\n") | save --append $log_file
}

def opencode_model [settings_file: string] {
  if ($settings_file | path exists) {
    let settings = (open $settings_file)
    let configured = ($settings | get -o opencode_model | default '')
    if (($configured | str trim | str length) > 0) {
      $configured
    } else {
      'opencode/big-pickle'
    }
  } else {
    'opencode/big-pickle'
  }
}

def run_model [message: string, model: string, continue_session: bool] {
  try {
    let line = if $continue_session {
      (^opencode run --format json --model $model --continue $message
      | lines
      | where ($it | str contains '"type":"text"')
      | first)
    } else {
      (^opencode run --format json --model $model $message
      | lines
      | where ($it | str contains '"type":"text"')
      | first)
    }

    let text = ($line | from json | get part.text | str trim)
    { ok: true, text: $text }
  } catch {|err|
    { ok: false, text: ($err | to text) }
  }
}

log 'INFO' 'Queue processor started' $log_file
log 'INFO' $"Watching: ($queue_incoming)" $log_file

loop {
  let files = (
    glob ($queue_incoming | path join '*.json')
    | sort
  )
  if (($files | length) > 0) {
    log 'DEBUG' $"Found (($files | length)) messages in queue" $log_file
  }

  for incoming_path in $files {
    let file_name = ($incoming_path | path basename)
    let processing_path = ($queue_processing | path join $file_name)

    try {
      mv $incoming_path $processing_path
      let msg = (open $processing_path)
      let channel = ($msg | get -o channel | default 'unknown')
      let sender = ($msg | get -o sender | default 'unknown')
      let message = ($msg | get -o message | default '')
      let message_id = ($msg | get -o messageId | default $"($file_name | str replace '.json' '')")

      log 'INFO' $"Processing [($channel)] from ($sender): ($message)" $log_file

      let should_reset = ($reset_flag | path exists)
      if $should_reset { rm -f $reset_flag }

      let model = (opencode_model $settings_file)
      let result = (run_model $message $model (not $should_reset))
      let reply = if $result.ok {
        $result.text
      } else {
        log 'ERROR' $"opencode error: ($result.text)" $log_file
        'Sorry, I encountered an error processing your request.'
      }

      let clean_reply = if (($reply | str length) > 4000) {
        ($reply | str substring 0..3900) + "\n\n[Response truncated...]"
      } else {
        $reply
      }

      let response = {
        channel: $channel,
        sender: $sender,
        message: $clean_reply,
        originalMessage: $message,
        timestamp: (((date now | into int) / 1_000_000) | into int),
        messageId: $message_id
      }

      let out_name = if $channel == 'heartbeat' {
        $"($message_id).json"
      } else {
        let now_ms = (((date now | into int) / 1_000_000) | into int)
        $"($channel)_($message_id)_($now_ms).json"
      }
      let out_path = ($queue_outgoing | path join $out_name)

      $response | to json | save -f $out_path
      rm -f $processing_path
      log 'INFO' $"Response ready [($channel)] ($sender)" $log_file
    } catch {|err|
      log 'ERROR' $"Processing error: ($err)" $log_file
      if ($processing_path | path exists) {
        mv $processing_path $incoming_path
      }
    }
  }

  sleep 1sec
}
