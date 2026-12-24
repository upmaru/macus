# Spec Delta

## ADDED Requirements

### Requirement: Docker response limits

The gateway SHALL bound every admitted Docker response, and the bound SHALL depend on what the request is for. Followed container logs, events, streaming stats and container wait SHALL end no later than 24 hours after they start. Image pull, push, load and save, a classic build, container export and container archive SHALL end no later than 1 hour after they start. Every other ordinary request SHALL end no later than 5 minutes after it starts. No internal limit of the transport to the engine SHALL end an ordinary or upgraded stream before the limit of its request. A limit MUST NOT cause a request to be sent to the engine again.

#### Scenario: Following logs for longer than an ordinary request

- **WHEN** `docker logs -f` follows a container that keeps writing for more than 5 minutes
- **THEN** the client keeps receiving output

#### Scenario: Attached command longer than a minute

- **WHEN** an attached command keeps writing for more than 60 seconds
- **THEN** its stream stays open until the command ends

#### Scenario: Create without an answer

- **WHEN** the engine never answers a container create
- **THEN** the request ends within 5 minutes, the engine received it once, and the next create can proceed

#### Scenario: Revoked during a follow

- **WHEN** a client's certificate is revoked while it follows logs
- **THEN** the response ends within 5 seconds, whatever time its limit has left
