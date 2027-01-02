# The tests against a real exOS need its checkout
# (Integration/scripts/check-real-exos.sh).
#
# A message that has to come is waited for longer than the default 100 ms, which a busy
# machine can exceed. A test whose message comes takes no longer.
ExUnit.start(
  assert_receive_timeout: 5_000,
  exclude: if(System.get_env("EXOS_SOURCE", "") == "", do: [:real_exos], else: [])
)
