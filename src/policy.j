# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <jennifer@mplx.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * The policy interface: what a deployment permits.
 *
 * A deployment names an identity provider, a forge, and a policy (specification
 * 12.6). A policy does no I/O: it receives facts already gathered (the subject,
 * the requested scope, the source-authority outcome) and answers allow or deny,
 * so every publishing decision sits in one auditable, network-free module.
 *
 * The structs live here because a struct type is identified by
 * `(module, name)`: a `Policy` declared in each policy module would be three
 * incompatible types. For the same reason the subject is `identity.Subject`,
 * not redeclared.
 *
 * A policy may only subtract. It can refuse a claim the specification allows,
 * never permit a name outside the naming grammar, since a conforming client
 * could not install the record.
 * @module policy
 * @example
 * import "./policy/derived.j" as derived;
 * def p as policy.Policy init derived.policy();
 * def d as policy.Decision init $p.mayClaim($subject, "mplx", $reserved);
 */

use strings;

/** A refusal's `code`: the policy, or the caller's standing, does not allow it. */
export def const DENIED as string init "denied";
/** A refusal's `code`: the name is reserved by the deployment. */
export def const RESERVED as string init "reserved";
/** A refusal's `code`: the name is already held (by the caller or another account). */
export def const HELD as string init "held";
/** A refusal's `code`: the name is outside the grammar. */
export def const INVALID as string init "invalid";

/**
 * An answer, with its reason. The specification requires a refusal to name its
 * cause. A caller decides by `code`, never by the reason's text.
 * @field allowed {bool} whether the action is permitted
 * @field reason {string} why, phrased for the person who will read it
 * @field code {string} "" when allowed; else `DENIED`, `RESERVED`, `HELD` or
 *     `INVALID`
 */
export def struct Decision {
    allowed as bool,
    reason as string,
    code as string
};

/**
 * A deployment's policy, as a set of pure predicates.
 * @field name {string} the policy's name, as configured
 * @field mayClaim {func} `func(identity.Subject, scope, reserved) -> Decision`:
 *     may this subject self-claim this scope? Operator grants skip this.
 */
export def struct Policy {
    name as string,
    mayClaim as func
};

/**
 * Allow, with a reason.
 * @param reason {string} why it was allowed
 * @return {Decision} an allowing decision
 */
export func allow(reason as string) as Decision {
    return Decision{allowed: true, reason: $reason, code: ""};
}

/**
 * Refuse, with a reason the caller can be shown (code `DENIED`).
 * @param reason {string} why it was refused
 * @return {Decision} a refusing decision
 */
export func deny(reason as string) as Decision {
    return Decision{allowed: false, reason: $reason, code: DENIED};
}

/**
 * Report whether a scope is on the reserved list. The comparison is against the
 * folded name, so reserving `Jennifer` also reserves `jennifer`.
 * @param scope {string} the scope being asked for
 * @param reserved {list of string} the deployment's reserved names
 * @return {bool} true when the scope is reserved
 */
export func isReserved(scope as string, reserved as list of string) as bool {
    def want as string init strings.lower(strings.trim($scope));
    for (def name in $reserved) {
        if (strings.lower(strings.trim($name)) == $want) {
            return true;
        }
    }
    return false;
}

/**
 * The refusal every policy gives for a reserved scope (code `RESERVED`).
 * @param scope {string} the scope being asked for
 * @return {Decision} a refusing decision naming the cause
 */
export func reservedDenial(scope as string) as Decision {
    return Decision{
        allowed: false,
        reason: "the scope @" + $scope + " is reserved; ask an operator",
        code: RESERVED
    };
}

