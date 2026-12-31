import Config

config :logger, level: :info

# The immutable source revision this release is built from, recorded at
# build time (Macus.Build).
config :macus, Macus.Build,
  revision: System.get_env("MACUS_SOURCE_REVISION"),
  cassette_sha256: System.get_env("MACUS_CASSETTE_SHA256")

# Who this installation is for exOS, sent to an appliance that can name the
# host of its data disk (Macus.ExOS.SeedDelivery).
config :macus, Macus.ExOS.SeedDelivery,
  seed: {Macus.ExOS.Identity, :seed, []},
  compare: {Macus.ExOS.Identity, :compare, []},
  baseline: {Macus.ExOS.BaselineDelivery, :bring_in_line, []},
  settle: {Macus.ExOS.Identity, :settle, []},
  signer: {Macus.ExOS.Identity, :signer, []}
