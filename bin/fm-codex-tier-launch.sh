#!/usr/bin/env bash
# Print the checked Fast opt-in, optionally followed by "model <id>", or the reason to use Standard.
# Usage: fm-codex-tier-launch.sh <opt-in-file> <state-dir> <model> <codex-bin>
# The config/codex-service-tier section in docs/configuration.md owns the policy.

script_dir=${BASH_SOURCE[0]%/*}
# shellcheck source=bin/fm-config-inherit-lib.sh
. "$script_dir/fm-config-inherit-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$script_dir/fm-timeout-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$script_dir/fm-quota-axi-lib.sh"

fm_codex_tier_config() {
  perl -MFcntl=O_RDONLY,O_NONBLOCK,O_NOFOLLOW -e '
    sysopen(my $file, $ARGV[0], O_RDONLY | O_NONBLOCK | O_NOFOLLOW) or exit 0;
    -f $file or exit 0;
    my $size = read($file, my $config, 256);
    defined $size && $size < 256 && eof($file) or exit 0;
    print $config if $config =~ /\Afast(?:\ncredit-cap [0-9]+(?:\.[0-9]+)?)?\n?\z/;
  ' -- "$1"
}

codex_launch_profile() {
  # shellcheck disable=SC2016 # The quoted program is interpreted by Perl.
  fm_run_timed 5 perl -MCwd=getcwd -MIPC::Open2 -MJSON::PP -MIO::Handle -e '
    for my $key (qw(OPENAI_API_KEY CODEX_API_KEY CODEX_ACCESS_TOKEN OPENAI_BASE_URL)) {
      exit 1 if ($ENV{$key} // "") ne "";
    }
    exit 1 if grep { exists $ENV{$_} } qw(
      OPENAI_FEDERATION_RULE_ID OPENAI_IDENTITY_TOKEN_FILE OPENAI_IDENTITY_TOKEN_SOURCE
      OPENAI_SPIFFE_AUDIENCE OPENAI_SPIFFE_ID SPIFFE_ENDPOINT_SOCKET OPENAI_WORKLOAD_IDENTITY_CONTEXT
    );
    my $pid = open2(my $output, my $input, $ARGV[0], "app-server", "--listen", "stdio://");
    $input->autoflush(1);
    sub call {
      my ($id, $method, $params) = @_;
      my $request = {id => $id, method => $method};
      $request->{params} = $params if defined $params;
      print $input encode_json($request), "\n";
      while (my $line = <$output>) {
        my $response = decode_json($line);
        return $response->{result} if defined $response->{id} && $response->{id} eq $id;
      }
      die "Codex closed the connection";
    }
    sub first_party_chatgpt {
      my ($config) = @_;
      return 0 unless ref($config) eq "HASH";
      return 0 if ($config->{model_provider} // "openai") ne "openai";
      return 0 if ($config->{openai_base_url} // "") ne "";
      return 0 if grep { $config->{features}{$_} } qw(runtime_agent_instances use_agent_identity);
      return 0 if ($config->{chatgpt_base_url} // "https://chatgpt.com/backend-api/")
        !~ m{\Ahttps://chatgpt\.com/backend-api/?\z};
      my $provider = $config->{model_providers}{openai} // {};
      return 0 unless ref($provider) eq "HASH";
      return !grep { defined $provider->{$_} }
        qw(base_url env_key experimental_bearer_token auth gateway_oauth http_headers env_http_headers);
    }

    my $profile = eval {
      call(1, "initialize", {
        clientInfo => {name => "firstmate", version => "1"},
        capabilities => {experimentalApi => JSON::PP::true},
      }) or die "Codex initialization failed";
      print $input "{\"method\":\"initialized\"}\n";
      my $cwd = getcwd() // die "Unresolved workspace directory";
      my $config = call(2, "config/read", {cwd => $cwd, includeLayers => JSON::PP::true});
      my $managed = call(3, "configRequirements/read");
      ref($managed) eq "HASH" && exists $managed->{requirements}
        or die "Unverified managed requirements";
      my $requirements = $managed->{requirements} // {};
      ref($requirements) eq "HASH" or die "Unverified managed requirements";
      first_party_chatgpt($config->{config}) && first_party_chatgpt({
        model_provider => $requirements->{modelProvider},
        model_providers => $requirements->{modelProviders},
        chatgpt_base_url => $requirements->{chatgptBaseUrl},
        features => $requirements->{featureRequirements},
      }) or die "Unverified inference configuration";
      my $fast_pin = $requirements->{featureRequirements}{fast_mode};
      if (defined $fast_pin && !$fast_pin) {
        {fastDisabled => JSON::PP::true};
      } else {
        my $account = call(4, "account/read", {refreshToken => JSON::PP::false});
        ($account->{workspaceRouting}{backendOrigin} // "") eq "https://chatgpt.com"
          or die "Unverified inference endpoint";
        my $workspace = $account->{workspaceRouting}{chatgptAccountId};
        my $email = $account->{account}{email};
        $account->{account}{type} eq "chatgpt" && defined $workspace && defined $email
          or die "Unverified ChatGPT account";
        my $model = $config->{config}{model};
        my $layers = $config->{layers};
        if (defined $model && ref($layers) eq "ARRAY" &&
          !grep {
            defined $_->{disabledReason} && ($_->{name}{type} // "") eq "project" &&
              defined $_->{config}{model} && $_->{config}{model} ne $model
          } @$layers) {
          {login => "$workspace $email", model => $model};
        } else {
          {login => "$workspace $email"};
        }
      }
    };
    kill "TERM", $pid;
    waitpid $pid, 0;
    defined $profile or exit 1;
    print encode_json($profile), "\n";
  ' "$1"
}

codex_tier_quota_reason() {
  local state=$1 model=$2 binary=$3 cap=$4
  local raw row='' login profile remaining workspace_limits used_credits runway outcome=invalid configured_model=''
  local probe_status=0
  if [[ "${CODEX_HOME:-}" != /* ]]; then
    printf 'Codex quota unknown: launch Codex home is unresolved\n'
    return
  fi
  raw=$(fm_run_timed 20 quota-axi --provider codex --profile-only --full --json </dev/null) || probe_status=$?
  if printf '%s\n' "$raw" | fm_quota_json_valid; then
    row=$(jq -ce '.providers[] | select(.provider == "codex")' <<< "$raw") || row=
    # quota-axi reports rate limits in JSON even when the sole probe exits nonzero.
    if [ -n "$row" ] && jq -e '.state.status == "rate_limited"' <<< "$row" >/dev/null; then
      printf 'Codex is rate-limited\n'
      return
    fi
  elif [ "$probe_status" -eq 0 ]; then
    printf 'Codex quota unknown: quota-axi returned an unreadable report\n'
    return
  fi
  if [ "$probe_status" -ne 0 ]; then
    printf 'Codex quota unknown: native quota-axi probe failed or timed out (Fast requires quota-axi 0.1.44 or later with --profile-only)\n'
    return
  fi
  if [ -z "$row" ]; then
    printf 'Codex quota unknown: no Codex report\n'
    return
  fi
  if ! login=$(jq -er '
    select(.source == "oauth" and .state.status == "fresh" and .state.stale == false and .state.reused != true) |
    .account |
    (.accountId | strings | select(test("^[A-Za-z0-9_-]+$"))) as $workspace |
    (.email | strings | select(test("^[^[:space:][:cntrl:]]+@[^[:space:][:cntrl:]]+$"))) as $email |
    "\($workspace) \($email)"
  ' <<< "$row"); then
    printf 'Codex quota unknown: native reading could not be matched to the destination login\n'
    return
  fi
  if ! profile=$(codex_launch_profile "$binary"); then
    printf 'Codex quota unknown: inference credential could not be verified for the destination login\n'
    return
  fi
  if jq -e '.fastDisabled == true' <<< "$profile" >/dev/null; then
    printf 'Codex managed policy disables Fast\n'
    return
  fi
  if [ "$(jq -r '.login // empty' <<< "$profile")" != "$login" ]; then
    printf 'Codex quota unknown: native reading could not be matched to the destination login\n'
    return
  fi
  if [ -z "$model" ] || [ "$model" = default ]; then
    if ! configured_model=$(jq -er '.model | strings | select(
      test("\\A[A-Za-z0-9][A-Za-z0-9._-]*\\z") and . != "default"
    )' <<< "$profile"); then
      printf 'Codex configured model could not be verified across project trust\n'
      return
    fi
    model=$configured_model
  fi
  if ! remaining=$(jq -er '
    .credits | select(. == null or type == "object") |
    select(.unlimited == null or .unlimited == false) |
    .remaining | if . == null then "" else numbers | select(isfinite and . >= 0) end
  ' <<< "$row"); then
    printf 'Codex credit balance unknown, so the cap cannot be checked\n'
    return
  fi
  if ! workspace_limits=$(jq -ce '
    .windows | arrays | [.[] | select(.id | test("^spend_control(_[0-9]+)?$"))]
  ' <<< "$row"); then
    printf 'Codex credit spend is unknown, so the cap cannot be checked\n'
    return
  fi
  used_credits=$(jq -r '[.[].usedCredits | numbers | select(isfinite and . >= 0)] | max // ""' <<< "$workspace_limits") || return 1
  if [ -n "$remaining" ] || { [ -n "$cap" ] && [ -n "$used_credits" ]; }; then
    outcome=$(perl -MMath::BigFloat -MFcntl=O_RDONLY,O_NONBLOCK,O_NOFOLLOW -e '
      my ($login, $remaining, $cap, $used) = map { chomp; $_ } <STDIN>;
      sysopen(my $baseline, $ARGV[0], O_RDONLY | O_NONBLOCK | O_NOFOLLOW) or exit 1;
      my (undef, undef, $mode, undef, $owner) = stat($baseline);
      defined $mode && -f _ && $owner == $> && !($mode & 0077) or exit 1;
      local $/;
      my $record = <$baseline> // "";
      $record =~ /\A\Q$login\E ([0-9]+(?:\.[0-9]+)?)\n?\z/ or exit 1;
      my $initial = $1;
      if (length($cap) && length($used) && Math::BigFloat->new($used)->bcmp($cap) >= 0) {
        print "capped";
        exit;
      }
      length($remaining) or exit 1;
      my $drawn = Math::BigFloat->new($initial)->bsub($remaining);
      print $drawn->is_neg ? "above" : length($cap) && $drawn->bcmp($cap) >= 0 ? "capped" : "ok";
    ' -- "$state/codex-credit-baseline" <<EOF
$login
$remaining
$cap
$used_credits
EOF
) || outcome=invalid
    case "$outcome" in
      above|capped)
        printf '%s\n' "$outcome"
        return
        ;;
    esac
  fi
  if [ -n "$cap" ]; then
    if [ -z "$remaining" ]; then
      printf 'Codex credit balance unknown, so the cap cannot be checked\n'
      return
    fi
    if [ "$outcome" != ok ]; then
      printf 'Codex credit baseline missing, invalid, or not private for the destination login\n'
      return
    fi
  elif [ -n "$remaining" ] ||
    jq -e 'any(.[]; .usedCredits != null or .remainingCredits != null)' <<< "$workspace_limits" >/dev/null; then
    printf 'Codex credit spend reported without a configured credit cap\n'
    return
  fi
  runway=$(jq -er '
    [.quotaSemantics.effectiveAvailability[] | select(.scope == "all_models")] |
    select(length == 1) | .[0] | select(.status == "known") |
    select(.runway.status != "unknown") |
    if .effectivePercentRemaining == 0 then "exhausted_now" else .runway.status end
  ' <<< "$row") || {
    printf 'Codex quota unknown: account-wide availability is unresolved\n'
    return
  }
  if ! jq -e --arg model "$model" '
    ($model | ascii_downcase) as $id |
    ["gpt-5.3-codex-spark", "codex_bengalfox"] as $spark |
    (if ($spark | index($id)) != null then $spark else [$id] end |
      map("model:" + .)) as $scopes |
    [.quotaSemantics.effectiveAvailability[] |
      select((.scope | ascii_downcase) as $scope | $scopes | index($scope) != null)] as $matched |
    (($matched | length) > 0 or $id == "gpt-6.2-sol" or $id == "gpt-6.2-astra") and
    all($matched[]; .status == "known" and .effectivePercentRemaining > 0 and
      (.runway.status == "through_reset" or .runway.status == "projected_exhaustion"))
  ' <<< "$row" >/dev/null; then
    printf 'Codex model quota is exhausted or unresolved\n'
    return
  fi
  if [ "$runway" = exhausted_now ]; then
    if ! jq -e '.credits.remaining | numbers | . > 0' <<< "$row" >/dev/null; then
      printf 'Codex plan allowance is exhausted with no verified credits to continue\n'
      return
    elif ! jq -e '
      def positive: type == "number" and isfinite and . > 0;
      all(.[]; (.remainingCredits != null or .percentRemaining != null) and
        (.remainingCredits == null or (.remainingCredits | positive)) and
        (.percentRemaining == null or (.percentRemaining | positive)))
    ' <<< "$workspace_limits" >/dev/null; then
      printf 'Codex workspace credit allowance is exhausted or unresolved\n'
      return
    fi
  fi
  if [ -n "$configured_model" ]; then
    printf 'model %s\n' "$configured_model"
  fi
}

codex_expiry_reason() {
  local today cutoff=2026-12-31
  if ! today=$(date +%Y-%m-%d) || ! [[ "$today" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    printf 'local date is unknown\n'
  elif [[ "$today" > "$cutoff" ]]; then
    printf 'the opt-in expired after %s\n' "$cutoff"
  fi
}

codex_tier_recheck() {
  local file=$1 state=$2 config=$3 current_config
  if ! current_config=$(fm_codex_tier_config "$file") || [ "$current_config" != "$config" ]; then
    printf 'config/codex-service-tier changed or was removed during preflight\n'
  elif [ "$(fm_config_source_present "$state/codex-credit-rollout-stopped")" != 0 ]; then
    printf 'Codex credit rollout was stopped earlier or its status is unavailable\n'
  else
    codex_expiry_reason
  fi
}

codex_tier_reason() {
  local file=$1 state=$2 model=$3 binary=$4 config cap reason recheck
  local stop_path="$2/codex-credit-rollout-stopped"
  if ! config=$(fm_codex_tier_config "$file") || [ -z "$config" ]; then
    printf 'config/codex-service-tier is malformed or unreadable\n'
    return
  fi
  cap=${config#*$'\n'credit-cap }
  [ "$cap" != "$config" ] || cap=
  if [ "$(fm_config_source_present "$stop_path")" != 0 ]; then
    printf 'Codex credit rollout was stopped earlier or its status is unavailable\n'
    return
  fi
  reason=$(codex_expiry_reason)
  if [ -n "$reason" ]; then
    printf '%s\n' "$reason"
    return
  fi
  reason=$(codex_tier_quota_reason "$state" "$model" "$binary" "$cap") || return 1
  recheck=$(codex_tier_recheck "$file" "$state" "$config") || return 1
  if [ -n "$recheck" ]; then
    printf '%s\n' "$recheck"
    return
  fi
  case "$reason" in
    above|capped)
      if ! mkdir -m 700 -- "$stop_path" && [ ! -d "$stop_path" ]; then
        printf 'Codex credit rollout stop could not be recorded\n'
      elif [ "$reason" = above ]; then
        printf 'Codex credit balance exceeds the baseline\n'
      else
        printf 'Codex credit cap reached\n'
      fi
      ;;
    '') printf '%s\n' "$config" ;;
    model\ *) printf '%s\n%s\n' "$config" "$reason" ;;
    *) printf '%s\n' "$reason" ;;
  esac
}

if [ "$1" = --recheck ]; then
  codex_tier_recheck "${@:2}" 2>/dev/null
else
  codex_tier_reason "$@" 2>/dev/null
fi
