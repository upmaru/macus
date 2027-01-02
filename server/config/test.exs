import Config

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :macus, MacusWeb.Endpoint,
  secret_key_base: "0T/MKhAODm79BKpmGpYHuVerOL3kBX3LaHN2cFYDXkNObLM7iqWpNjufLFTlnKrR",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Streams of revoked credentials close only when a test checks.
config :macus, Macus.Auth.Streams, interval_ms: :manual

# Live sockets of revoked certificates close only when a test sweeps.
config :macus, Macus.Live, revocation_interval: :manual

# Store expiry runs only when a test asks for it.
config :macus, Macus.Store, expiry_interval: :manual

# No test reaches the real image server. Those with a scripted one say where it is.
config :macus, Macus.Access.Images.Catalog, address: "127.0.0.1", port: 1, cacerts: []
