# The tests against a real exOS need its checkout
# (Integration/scripts/check-real-exos.sh).
ExUnit.start(exclude: if(System.get_env("EXOS_SOURCE", "") == "", do: [:real_exos], else: []))
