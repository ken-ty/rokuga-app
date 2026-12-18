-- rec-toggle が置く stop-request ファイルを見て、録画を正しく止める。
-- 録画中に OBS を終了すると、OBS 33 は終了処理で固まることがあるため、
-- 先に録画を止めてから終了する（終了は rec-toggle がする）。
obs = obslua

local trigger = os.getenv("HOME") .. "/Library/Application Support/MeetingRecorder/stop-request"

local function check()
  local f = io.open(trigger, "r")
  if f == nil then return end
  f:close()
  os.remove(trigger)
  if obs.obs_frontend_recording_active() then
    obs.obs_frontend_recording_stop()
  end
end

function script_description()
  return "会議録画: stop-request ファイルが置かれたら録画を止める"
end

function script_load(settings)
  obs.timer_add(check, 500)
end

function script_unload()
  obs.timer_remove(check)
end
