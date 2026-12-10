# frozen_string_literal: true

module Busybee
  # Base class for all gem operation errors.
  # Never raised directly; exists for `rescue Busybee::Error`.
  Error = Class.new(StandardError)

  # There are two error classes not contained here which serve special purposes:
  # - Busybee::GRPC::Error is used by the GRPC layer to wrap GRPC::BadStatus errors;
  #   it inherits from Busybee::Error
  # - Busybee::Worker::Shutdown is used to signal the need to shut down a running
  #   process; it inherits from Exception directly
  # See their class files for details.

  # Errors below this point are specific and semantic -- they are used in just one or two
  # places, and their name tells you exactly what went wrong:

  # Raised when staging a business ID on a job whose process instance already has one
  BusinessIdAlreadyAssigned = Class.new(Error)

  # Raised when Credentials.build cannot determine credential type from provided params.
  # This happens when params are provided but don't match any known credential type pattern,
  # and no explicit credential_type is configured.
  CannotDetectCredentials = Class.new(Error)

  # Raised when job variables or headers JSON cannot be parsed
  InvalidJobJson = Class.new(Error)

  # Raised when OAuth2 token endpoint returns invalid JSON
  InvalidOAuthResponse = Class.new(Error)

  # Raised when a Worker DSL declaration is invalid (conflicting options, bad values, etc.)
  InvalidWorkerDefinition = Class.new(Error)

  # Raised when required inputs are missing from job variables/headers
  MissingInput = Class.new(Error)

  # Raised when required outputs are missing from perform's return value
  MissingOutput = Class.new(Error)

  # Raised when the CLI is invoked with no worker class arguments
  NoWorkersSpecified = Class.new(Error)

  # Raised when attempting to complete, fail, or throw error on a job that has already been handled
  JobAlreadyHandled = Class.new(Error)

  # Raised when OAuth2 token refresh fails (HTTP error from token endpoint)
  OAuthTokenRefreshFailed = Class.new(Error)

  # Raised when a call hook tries to make a client call of its own
  ReentrantCall = Class.new(Error)

  # Raised when attempting to iterate a stream that has been closed
  StreamAlreadyClosed = Class.new(Error)

  # Raised when perform returns output keys not declared in the worker's output DSL
  UndeclaredOutput = Class.new(Error)

  # Raised when a worker class name cannot be resolved to a constant
  WorkerNotFound = Class.new(Error)
end
