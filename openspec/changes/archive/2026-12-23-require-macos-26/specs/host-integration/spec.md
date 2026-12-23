# Spec Delta

## MODIFIED Requirements

### Requirement: Supported hosts

The runtime SHALL support Apple Silicon on macOS 26+ and use Apple Virtualization.framework directly. Unsupported hardware or denied virtualization policy SHALL produce explicit capability errors.

#### Scenario: No virtualization

- **WHEN** the platform reports virtualization unavailable
- **THEN** start fails before changing durable runtime state
