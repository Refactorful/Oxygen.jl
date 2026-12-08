module MCPTypeUtils

using ..CoreTypes: Nullable
using ..MCPTypes: MCPConfig, MCPConstraint, MCPMetadata, MCPParamSpec
using ...Errors: ValidationError

export parse_mcp_parameters, parse_mcp_parameter_specs, normalize_mcp_config,
    merge_mcp_configs, resolve_mcp_config, validate_constraint_types, check_constraints,
    constraint_keyword, constraint_limit, constraint_dict

# Keys that identify a parameter or a metadata field must be Symbols. This keeps
# them comparable to reflected parameter names without the String->Symbol
# coercion that would silently mask a typo, and lets `get` work uniformly across
# `NamedTuple` and `Dict` metadata.
symbol_key(key::Symbol) :: Symbol = key
symbol_key(key) = throw(ArgumentError(
    "MCP metadata and parameter names must be Symbols, got a $(typeof(key)): $(repr(key))"))

# MCP description text: `nothing` means "not supplied" rather than the string "nothing"
mcp_description(::Nothing) :: String = ""
mcp_description(value::Any) :: String = string(value)

# Normalize a collection of parameter declarations into an iterable of `(key, value)` pairs
mcp_entries(::Nothing) = ()
mcp_entries(params::Union{AbstractDict,NamedTuple}) = pairs(params)
mcp_entries(params::AbstractVector) = params
mcp_entries(param::Pair) = (param,)
mcp_entries(::Any) = throw(ArgumentError("Invalid parameter metadata: expected a Dict, NamedTuple, Pair, or vector of Pairs"))

const NUMERIC_CONSTRAINTS = ("minimum", "maximum", "exclusiveMinimum",
                             "exclusiveMaximum", "multipleOf")
const STRING_CONSTRAINTS = ("minLength", "maxLength", "pattern")
const ARRAY_CONSTRAINTS = ("minItems", "maxItems", "uniqueItems")
const CONSTRAINT_KEYS = Set([
    NUMERIC_CONSTRAINTS..., STRING_CONSTRAINTS..., ARRAY_CONSTRAINTS...,
])

const PARAM_METADATA_KEYS = Set((:description, :constraints))

constraint_keyword(::MCPConstraint{K}) where {K} = String(K)
constraint_limit(constraint::MCPConstraint) = constraint.limit

"""
    constraint_dict(constraints::AbstractVector{<:MCPConstraint}) :: Dict{String,Any}

Convert compiled constraints back to the JSON Schema keyword/value object used
in a parameter's schema.
"""
constraint_dict(constraints::AbstractVector{<:MCPConstraint}) =
    Dict{String,Any}(constraint_keyword(c) => constraint_limit(c) for c in constraints)

# Validate and normalize one constraint value. Length-like limits must be
# non-negative integers and `pattern` must compile, so authoring errors surface
# at registration rather than on the first call.
function normalize_constraint_value(name::String, value)
    if name == "multipleOf"
        if !(value isa Real) || value isa Bool || value <= 0
            throw(ArgumentError("Constraint `multipleOf` must be a positive number"))
        end
    elseif name in NUMERIC_CONSTRAINTS
        if !(value isa Real) || value isa Bool
            throw(ArgumentError("Constraint `$name` must be a number"))
        end
    elseif name in ("minLength", "maxLength", "minItems", "maxItems")
        if !(value isa Integer) || value < 0
            throw(ArgumentError("Constraint `$name` must be a non-negative integer"))
        end
    elseif name == "pattern"
        if !(value isa AbstractString)
            throw(ArgumentError("Constraint `pattern` must be a string"))
        end
        try
            Regex(value)
        catch error
            throw(ArgumentError("Invalid MCP constraint `pattern`: $(sprint(showerror, error))"))
        end
    elseif name == "uniqueItems"
        if !(value isa Bool)
            throw(ArgumentError("Constraint `uniqueItems` must be a Bool"))
        end
    end
    return value
end

function normalize_constraints(constraints) :: Vector{MCPConstraint}
    normalized = MCPConstraint[]
    for (key, value) in mcp_entries(constraints)
        name = String(symbol_key(key))
        if !(name in CONSTRAINT_KEYS)
            throw(ArgumentError(
                "Unsupported MCP parameter constraint `$name`. Supported constraints: " *
                join(sort!(collect(CONSTRAINT_KEYS)), ", ")))
        end
        push!(normalized, MCPConstraint{Symbol(name)}(normalize_constraint_value(name, value)))
    end
    return normalized
end

function parse_mcp_parameter_spec(value) :: MCPParamSpec
    if value isa NamedTuple || value isa AbstractDict
        for key in keys(value)
            symbol_key(key)
        end
        unknown = sort!(collect(setdiff(Set(keys(value)), PARAM_METADATA_KEYS)))
        if !isempty(unknown)
            throw(ArgumentError(
                "Unknown MCP parameter metadata key(s): $(join(string.(unknown), ", ")). " *
                "Use `description` and `constraints`; use the `names` map to override wire names"))
        end
        return MCPParamSpec(
            mcp_description(get(value, :description, "")),
            normalize_constraints(get(value, :constraints, nothing)))
    end
    return MCPParamSpec(mcp_description(value))
end

"""
    parse_mcp_parameter_specs(params) :: Dict{Symbol,MCPParamSpec}

Parse parameter metadata into `Symbol => MCPParamSpec` entries. `params` accepts
the same forms as `parse_mcp_parameters`; each value is either a plain
description or a `NamedTuple`/`Dict` with `description` and `constraints`.
"""
function parse_mcp_parameter_specs(params) :: Dict{Symbol,MCPParamSpec}
    specs = Dict{Symbol,MCPParamSpec}()
    for (key, value) in mcp_entries(params)
        specs[symbol_key(key)] = parse_mcp_parameter_spec(value)
    end
    return specs
end

"""
    parse_mcp_parameters(params) :: Dict{Symbol,String}

Parse a collection of parameter descriptions into a `Symbol => String` map.

`params` may be a `NamedTuple` or a `Dict` (with `Symbol` keys), a single
`Pair` (the common one-parameter shorthand), or a vector of `Pair`s. Each value
is either the parameter's human readable description or a structured
`(description = "...", constraints = (...))` entry. There is no per-parameter
wire-name override: use the `names` map in `mcp` metadata to expose a parameter
under a different JSON key. `parse_mcp_parameter_specs` is the shared parser
used by `@tool`/`tool` and by router/route `mcp` metadata; this helper returns
only the descriptions.
"""
function parse_mcp_parameters(params) :: Dict{Symbol,String}
    specs = parse_mcp_parameter_specs(params)
    return Dict{Symbol,String}(
        name => spec.description for (name, spec) in specs if !isempty(spec.description))
end

function constraint_members(T::Type) :: Vector{Type}
    if T isa Union
        return Type[member for member in Base.uniontypes(T)
                    if member !== Nothing && member !== Missing]
    end
    return Type[T]
end

function supports_constraint(T::Type, name::String) :: Bool
    T === Any && return true
    for member in constraint_members(T)
        if name in NUMERIC_CONSTRAINTS
            member <: Number && !(member <: Bool) && return true
        elseif name in STRING_CONSTRAINTS
            (member <: AbstractString || member <: Symbol) && return true
        elseif name in ARRAY_CONSTRAINTS
            member <: AbstractArray && return true
        end
    end
    return false
end

"""
    validate_constraint_types(paramname::Symbol, T::Type, constraints::AbstractVector{<:MCPConstraint})

Reject a constraint keyword that cannot apply to the reflected parameter type
(for example `minimum` on a `String`). `Any` accepts every constraint.
"""
function validate_constraint_types(
    paramname::Symbol,
    T::Type,
    constraints::AbstractVector{<:MCPConstraint}) :: Nothing

    for constraint in constraints
        name = constraint_keyword(constraint)
        if !supports_constraint(T, name)
            throw(ArgumentError(
                "Constraint `$name` does not apply to parameter `$paramname` of type `$T`"))
        end
    end
    return nothing
end

# Keywords only apply to values of the matching JSON type, so a constraint on a
# union member is ignored for the other members rather than failing the call.
constraint_satisfied(::MCPConstraint, value) = true

constraint_satisfied(c::MCPConstraint{:minimum}, value::Real) = value >= c.limit
constraint_satisfied(c::MCPConstraint{:maximum}, value::Real) = value <= c.limit
constraint_satisfied(c::MCPConstraint{:exclusiveMinimum}, value::Real) = value > c.limit
constraint_satisfied(c::MCPConstraint{:exclusiveMaximum}, value::Real) = value < c.limit
constraint_satisfied(c::MCPConstraint{:multipleOf}, value::Real) = iszero(rem(value, c.limit))

constraint_satisfied(c::MCPConstraint{:minLength}, value::Union{AbstractString,Symbol}) = length(string(value)) >= c.limit
constraint_satisfied(c::MCPConstraint{:maxLength}, value::Union{AbstractString,Symbol}) = length(string(value)) <= c.limit
constraint_satisfied(c::MCPConstraint{:pattern}, value::Union{AbstractString,Symbol}) = occursin(Regex(c.limit), string(value))

constraint_satisfied(c::MCPConstraint{:minItems}, value::AbstractArray) = length(value) >= c.limit
constraint_satisfied(c::MCPConstraint{:maxItems}, value::AbstractArray) = length(value) <= c.limit
constraint_satisfied(c::MCPConstraint{:uniqueItems}, value::AbstractArray) = !c.limit || allunique(value)

"""
    check_constraints(name::Symbol, value, constraints::AbstractVector{<:MCPConstraint})

Enforce a parameter's constraints against a coerced value, throwing a
`ValidationError` on the first failure.
"""
function check_constraints(
    name::Symbol,
    value,
    constraints::AbstractVector{<:MCPConstraint}) :: Nothing
    for constraint in constraints
        if !constraint_satisfied(constraint, value)
            key = constraint_keyword(constraint)
            limit = constraint_limit(constraint)
            throw(ValidationError(
                "Constraint `$key = $limit` failed for parameter `$name`: $(repr(value))"))
        end
    end
    return nothing
end

"""
    normalize_mcp_config(mcp) :: Nullable{MCPConfig}

Normalize the `mcp` metadata accepted by `router()` and route registration.
Each accepted container gets its own method below: `nothing` (meaning "not
specified", so the enclosing router's value is inherited), `false` (an
explicitly disabled config), `true` (an enabled config with defaults), a
`String` (an enabled config whose description is the string), and a
`NamedTuple`/`Dict` of overrides. Any other value throws.

The override container (`NamedTuple` or `Dict`) must use `Symbol` keys; the two
are normalized by the same helper.
"""
normalize_mcp_config(::Nothing) :: Nullable{MCPConfig} = nothing
normalize_mcp_config(mcp::Bool) :: Nullable{MCPConfig} = MCPConfig(enabled=mcp)
# A bare string is a description shorthand. This also makes the natural
# single-field form `mcp = (description = "...")` work, since Julia parses a
# one-element `(key = value)` as an assignment rather than a NamedTuple.
normalize_mcp_config(mcp::AbstractString) :: Nullable{MCPConfig} =
    MCPConfig(enabled=true, description=String(mcp))
normalize_mcp_config(mcp::NamedTuple) :: Nullable{MCPConfig} = normalize_mcp_overrides(mcp)
normalize_mcp_config(mcp::AbstractDict) :: Nullable{MCPConfig} = normalize_mcp_overrides(mcp)
normalize_mcp_config(mcp) :: Nullable{MCPConfig} = throw(ArgumentError(
    "Invalid `mcp` metadata: expected true, false, a description string, a NamedTuple, or a Dict"))

# Parse the `description`/`parameters`/`names`/`name` overrides carried by a
# `NamedTuple` or `Dict`, enforcing the symbols-only key policy.
function normalize_mcp_overrides(mcp::Union{NamedTuple,AbstractDict})
    for key in keys(mcp)
        symbol_key(key)
    end

    description = mcp_description(get(mcp, :description, ""))
    parameters = parse_mcp_parameter_specs(get(mcp, :parameters, nothing))

    names = Dict{Symbol,String}()
    for (key, value) in mcp_entries(get(mcp, :names, nothing))
        names[symbol_key(key)] = string(value)
    end

    toolname = get(mcp, :name, nothing)
    return MCPConfig(
        enabled = true,
        description = description,
        parameters = parameters,
        names = names,
        toolname = isnothing(toolname) ? nothing : string(toolname),
    )
end

# Merge by keyword, preserving the outer constraint order and appending any
# constraints that only the route declares.
function merge_constraints(
    outer::AbstractVector{<:MCPConstraint},
    route::AbstractVector{<:MCPConstraint}) :: Vector{MCPConstraint}

    route_by_key = Dict(constraint_keyword(c) => c for c in route)
    merged = MCPConstraint[]
    seen = Set{String}()
    for constraint in outer
        key = constraint_keyword(constraint)
        push!(merged, get(route_by_key, key, constraint))
        push!(seen, key)
    end
    for constraint in route
        key = constraint_keyword(constraint)
        if !(key in seen)
            push!(merged, constraint)
            push!(seen, key)
        end
    end
    return merged
end

function merge_parameter_spec(outer::MCPParamSpec, route::MCPParamSpec) :: MCPParamSpec
    return MCPParamSpec(
        isempty(route.description) ? outer.description : route.description,
        merge_constraints(outer.constraints, route.constraints))
end

function merge_parameter_specs(
    outer::Dict{Symbol,MCPParamSpec},
    route::Dict{Symbol,MCPParamSpec}) :: Dict{Symbol,MCPParamSpec}

    merged = copy(outer)
    for (name, spec) in route
        merged[name] = merge_parameter_spec(get(outer, name, MCPParamSpec()), spec)
    end
    return merged
end

"""
    merge_mcp_configs(outer::MCPConfig, route::MCPConfig) :: MCPConfig

Combine an enclosing router's config with a route's config, letting the route
win. `group` carries the router description so it can prefix the final text.
Parameter descriptions and constraints merge field by field, with route values
taking precedence.
"""
function merge_mcp_configs(outer::MCPConfig, route::MCPConfig) :: MCPConfig
    return MCPConfig(
        enabled = route.enabled,
        description = route.description,
        group = isempty(outer.description) ? outer.group : outer.description,
        parameters = merge_parameter_specs(outer.parameters, route.parameters),
        names = merge(outer.names, route.names),
        toolname = route.toolname,
    )
end

"""
    resolve_mcp_config(outer, route) :: Nullable{MCPConfig}

Determine the effective MCP metadata for a route. A disabled enclosing router is
authoritative: inner (route) metadata cannot re-enable it. An explicitly disabled
route (`mcp = false`) excludes the route. Otherwise the route's values override
the router's, with parameter descriptions/constraints/wire names merged.
"""
function resolve_mcp_config(outer::Nullable{MCPConfig}, route::Nullable{MCPConfig}) :: Nullable{MCPConfig}

    # A disabled router excludes its whole group; a route cannot opt back in.
    if !isnothing(outer) && !outer.enabled
        return nothing
    end

    if isnothing(route)
        if isnothing(outer)
            return nothing
        end
        # A router-level `name` would collide across every route, so only a
        # route may set the tool name.
        return isnothing(outer.toolname) ? outer : MCPConfig(
            enabled = outer.enabled, description = outer.description, group = outer.group,
            parameters = outer.parameters, names = outer.names, toolname = nothing)
    end
    if !route.enabled
        return nothing
    end
    if isnothing(outer)
        return route
    end
    return merge_mcp_configs(outer, route)
end

end
