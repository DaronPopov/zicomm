"""Host evidence and native authorization snapshots."""

from dataclasses import dataclass, field
from enum import IntEnum
from itertools import islice

from . import _native


class PeerSecurity(IntEnum):
    UNVERIFIED = 0
    HANDSHAKING = 1
    AUTHENTICATED_INTEGRITY = 2
    FAILED = 3


class Operation(IntEnum):
    OPEN_STREAM = 0
    SEND_FRAME = 1
    RECEIVE_FRAME = 2


class Effect(IntEnum):
    ALLOW = 0
    DENY = 1


class Denial(IntEnum):
    MISSING_POLICY = 17
    TRANSPORT_NOT_AUTHENTICATED = 18
    IDENTITY_UNAVAILABLE = 19
    IDENTITY_INVALID = 20
    NO_MATCHING_RULE = 21
    EXPLICIT_DENY = 22


@dataclass(frozen=True, slots=True)
class Identity:
    dns_name: str


@dataclass(frozen=True, slots=True)
class Evidence:
    """Same-connection attestation supplied by the trusted transport owner."""

    state: PeerSecurity
    verified_dns: str | None = None

    def snapshot(self, policy: "Policy | None") -> tuple:
        if policy is not None and not isinstance(policy, Policy):
            raise TypeError("expected a Policy or None")
        name = None if self.verified_dns is None else self.verified_dns.encode("ascii")
        return self.state, name, None if policy is None else policy._storage

    def identity(self) -> Identity:
        return Identity(_native._identity(self.snapshot(None)).decode("ascii"))


@dataclass(frozen=True, slots=True)
class Rule:
    dns_name: str
    operation: Operation
    effect: Effect


@dataclass(frozen=True, slots=True, init=False)
class Policy:
    revision: int
    _storage: object = field(repr=False)

    def __init__(self, revision: int, rules=()):
        rows = tuple((rule.dns_name.encode("ascii"), rule.operation, rule.effect)
                     for rule in islice(rules, 33))
        object.__setattr__(self, "_storage", _native._policy(revision, rows))
        object.__setattr__(self, "revision", revision)

    def authorize(self, evidence: Evidence, operation: Operation) -> "AuthorizationDecision":
        revision, status = _native._authorize(evidence.snapshot(self), operation)
        return AuthorizationDecision(revision, None if status == 0 else Denial(status))


@dataclass(frozen=True, slots=True)
class AuthorizationDecision:
    revision: int
    denial: Denial | None

    @property
    def allowed(self) -> bool:
        return self.denial is None
