# Fail when a help screen is not in the layout of AGENTS.md. Set name to its command,
# and LC_ALL=C, so that every awk counts a character of several bytes once.
BEGIN { split("Usage Description Commands Modes Arguments Options Examples Environment", titles, " ") }
function wrong(what) { print "FAIL: " name " --help " what; failed = 1 }
NR == 1 && $0 != "Usage:" { wrong("does not start with Usage:") }
{ text = $0; gsub(/[\200-\277]/, "", text) }
length(text) > 80 { wrong("has a line of more than 80 characters: " $0) }
/^[^ ]/ {
  place = 0
  for (i in titles) if ($0 == titles[i] ":") place = i + 0
  if (!place) wrong("has an unknown section: " $0)
  else if (place <= last) wrong("has " $0 " in the wrong place")
  last = place
  seen[$0] = 1
}
/^  -h, --help  +Show this help\.$/ { help = 1 }
END {
  for (i = 1; i <= 8; i++) if (titles[i] ~ /^(Description|Options|Examples)$/ && !seen[titles[i] ":"]) wrong("has no " titles[i] ":")
  if (!help) wrong("does not list \"-h, --help  Show this help.\"")
  exit failed
}
