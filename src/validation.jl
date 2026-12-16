module Validation

using ..Errors: ValidationError

export validate, validate_instance

"""
    validate(instance::T) where {T}

Global validation hook applied to values extracted from a request and to MCP
tool arguments. The default returns `true`; add a method for a type to validate
every instance of it.
"""
validate(::T) where {T} = true

"""
    validate_instance(name::Symbol, instance::T) :: T

Run the global `validate` hook for `instance`, throwing a `ValidationError`
naming the parameter when it fails. Returns the instance unchanged on success.
"""
function validate_instance(name::Symbol, instance::T) :: T where {T}
    if !validate(instance)
        impl = Base.which(validate, (T,))
        throw(ValidationError("Validation failed for $(name): $T \n|> $instance \n|> $impl"))
    end
    return instance
end

end # module Validation
