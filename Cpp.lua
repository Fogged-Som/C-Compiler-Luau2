-- MainVM - corrected full implementation
-- Roblox Luau interpreter for the C++-inspired syntax used in the supplied source.
-- Supported includes: #include <iostream>, <cmath>, <instance>
-- Output syntax: std::cout << value << std::endl;

-- Shared executor globals persist between MainVM executions.
local MAINVM_SHARED_GLOBALS = {}
local Source = ...

local function MainVM(source, options)
    options = options or {}
    assert(type(source) == "string", "[MainVM] Source must be a string")

    local VM = {
        includes = {},
        output = {},
        globals = {},
        steps = 0,
        maxSteps = options.maxSteps or 100000,
        exitCode = nil,
        returned = false,
    }

    local function fail(message, line)
        error("[MainVM] Line " .. tostring(line or "?") .. ": " .. tostring(message), 0)
    end

    ----------------------------------------------------------------
    -- LEXER
    ----------------------------------------------------------------
    local function lex(src)
        local tokens = {}
        local i, line = 1, 1

        local function add(kind, value, tokenLine)
            tokens[#tokens + 1] = {
                kind = kind,
                value = value,
                line = tokenLine or line,
            }
        end

        while i <= #src do
            local c = src:sub(i, i)

            if c == "\n" then
                line += 1
                i += 1
            elseif c:match("%s") then
                i += 1
            elseif src:sub(i, i + 1) == "//" then
                while i <= #src and src:sub(i, i) ~= "\n" do
                    i += 1
                end
            elseif src:sub(i, i + 1) == "/*" then
                local startLine = line
                i += 2
                local closed = false
                while i <= #src do
                    if src:sub(i, i + 1) == "*/" then
                        i += 2
                        closed = true
                        break
                    end
                    if src:sub(i, i) == "\n" then line += 1 end
                    i += 1
                end
                if not closed then fail("Unterminated block comment", startLine) end
            elseif c == '"' or c == "'" then
                local quote, startLine = c, line
                local value, closed = "", false
                i += 1
                while i <= #src do
                    c = src:sub(i, i)
                    if c == "\\" then
                        local n = src:sub(i + 1, i + 1)
                        local escapes = {
                            n = "\n", t = "\t", r = "\r",
                            ["\\"] = "\\", ['"'] = '"', ["'"] = "'",
                        }
                        value ..= escapes[n] or n
                        i += 2
                    elseif c == quote then
                        i += 1
                        closed = true
                        break
                    else
                        if c == "\n" then line += 1 end
                        value ..= c
                        i += 1
                    end
                end
                if not closed then fail("Unterminated string", startLine) end
                add("string", value, startLine)
            elseif c:match("%d") then
                local startLine = line
                local number = src:sub(i):match("^%d+%.?%d*[eE][+-]?%d+")
                or src:sub(i):match("^%d+%.?%d*")
                if not number then fail("Invalid number", line) end
                add("number", tonumber(number), startLine)
                i += #number
            elseif c:match("[%a_]") then
                local startLine = line
                -- Keep qualified names such as std::cout and instance::new as one token.
                local word = src:sub(i):match("^std::[%a_][%w_]*")
                or src:sub(i):match("^instance::[%a_][%w_]*")
                or src:sub(i):match("^Vector3::[%a_][%w_]*")
                or src:sub(i):match("^Vector2::[%a_][%w_]*")
                or src:sub(i):match("^UDim2?::[%a_][%w_]*")
                or src:sub(i):match("^CFrame::[%a_][%w_]*")
                or src:sub(i):match("^[%a_][%w_]*")
                add("identifier", word, startLine)
                i += #word
            else
                local startLine = line
                local three = src:sub(i, i + 2)
                local two = src:sub(i, i + 1)
                if three == "..." then
                    add("symbol", three, startLine)
                    i += 3
                elseif two == "==" or two == "!=" or two == "<=" or two == ">="
                or two == "&&" or two == "||" or two == "++" or two == "--"
                or two == "+=" or two == "-=" or two == "*=" or two == "/="
                or two == "<<" or two == ">>" or two == "::" then
                    add("symbol", two, startLine)
                    i += 2
                else
                    add("symbol", c, startLine)
                    i += 1
                end
            end
        end

        add("eof", "", line)
        return tokens
    end

    ----------------------------------------------------------------
    -- INCLUDE PROCESSING (preserve blank lines for correct line numbers)
    ----------------------------------------------------------------
    local cleaned = {}
    for lineText in (source .. "\n"):gmatch("(.-)\n") do
        local header = lineText:match("^%s*#include%s*<([^>]+)>%s*$")
        if header then
            VM.includes[header] = true
            cleaned[#cleaned + 1] = ""
        else
            cleaned[#cleaned + 1] = lineText
        end
    end

    if not VM.includes.iostream then
        fail("Missing #include <iostream>", 1)
    end

    local tokens = lex(table.concat(cleaned, "\n"))
    local pos = 1

    local function peek(offset)
        return tokens[pos + (offset or 0)] or tokens[#tokens]
    end
    local function is(value)
        return peek().value == value
    end
    local function take()
        local token = peek()
        if token.kind ~= "eof" then pos += 1 end
        return token
    end
    local function expect(value)
        if not is(value) then
            fail("Expected '" .. value .. "', got '" .. tostring(peek().value) .. "'", peek().line)
        end
        return take()
    end
    local function expectIdentifier(what)
        if peek().kind ~= "identifier" then
            fail("Expected " .. (what or "identifier") .. ", got '" .. tostring(peek().value) .. "'", peek().line)
        end
        return take()
    end

    ----------------------------------------------------------------
    -- PARSER
    ----------------------------------------------------------------
    local parseExpression, parseStatement, parseBlock, parseBody
    local precedence = {
        ["||"] = 1, ["or"] = 1,
        ["&&"] = 2, ["and"] = 2,
        ["=="] = 3, ["!="] = 3,
        ["<"] = 4, [">"] = 4, ["<="] = 4, [">="] = 4,
        ["+"] = 5, ["-"] = 5,
        ["*"] = 6, ["/"] = 6, ["%"] = 6,
        ["^"] = 7,
    }

    local function parseArguments()
        expect("(")
        local args = {}
        if not is(")") then
            repeat
                args[#args + 1] = parseExpression()
                if not is(",") then break end
                take()
            until false
        end
        expect(")")
        return args
    end

    local function parsePrimary()
        local t = take()
        local node

        if t.kind == "number" or t.kind == "string" then
            node = {kind = "literal", value = t.value, line = t.line}
        elseif t.value == "true" or t.value == "false" then
            node = {kind = "literal", value = t.value == "true", line = t.line}
        elseif t.value == "nil" then
            node = {kind = "literal", value = nil, line = t.line}
        elseif t.value == "(" then
            node = parseExpression()
            expect(")")
        elseif t.value == "{" then
            local items = {}
            while not is("}") do
                if peek().kind == "eof" then fail("Unterminated table constructor", t.line) end
                local key, value
                if peek().kind == "identifier" and peek(1).value == "=" then
                    key = take().value
                    expect("=")
                    value = parseExpression()
                elseif is("[") then
                    take()
                    key = parseExpression()
                    expect("]")
                    expect("=")
                    value = parseExpression()
                else
                    value = parseExpression()
                end
                items[#items + 1] = {key = key, value = value}
                if is(",") or is(";") then
                    take()
                elseif not is("}") then
                    fail("Expected ',' or '}'", peek().line)
                end
            end
            expect("}")
            node = {kind = "table", items = items, line = t.line}
        elseif t.value == "function" then
            local params = {}
            expect("(")
            if not is(")") then
                repeat
                    params[#params + 1] = expectIdentifier("parameter").value
                    if not is(",") then break end
                    take()
                until false
            end
            expect(")")
            local body
            if is("{") then body = parseBlock("}")
        elseif is("do") then body = parseBlock("end")
    else fail("Expected function body", peek().line) end
    node = {kind = "function", params = params, body = body, line = t.line}
elseif t.kind == "identifier" then
    node = {kind = "variable", name = t.value, line = t.line}
else
    fail("Unexpected expression token: '" .. tostring(t.value) .. "'", t.line)
end

-- Postfix operations: calls, member access, indexing, postfix ++/--.
while true do
    if is("(") then
        local args = parseArguments()
        node = {kind = "call", callee = node, args = args, line = node.line or t.line}
    elseif is(".") then
        take()
        local member = expectIdentifier("member name")
        node = {kind = "member", object = node, name = member.value, line = member.line}
    elseif is("[") then
        take()
        local index = parseExpression()
        expect("]")
        node = {kind = "index", object = node, index = index, line = t.line}
    elseif is(";") and peek(1).kind == "identifier"
    and ({FindFirstChild=true, WaitForChild=true, FindFirstAncestor=true,
    FindFirstAncestorOfClass=true, FindFirstChildOfClass=true,
    GetChildren=true, GetDescendants=true, GetService=true,
    FindService=true, Connect=true,
    IsA=true, Destroy=true, Clone=true})[peek(1).value] then
        take()
        local method = take()
        local args = {}
        if is("(") then args = parseArguments() end
        node = {kind = "methodCall", object = node, name = method.value,
        args = args, line = method.line}
    elseif is("++") or is("--") then
        local op = take().value
        node = {kind = "postfix", op = op, target = node, line = t.line}
    else
        break
    end
end
return node
end

local function parseUnary()
    if is("!") or is("-") or is("+") or is("not") then
        local token = take()
        return {kind = "unary", op = token.value, value = parseUnary(), line = token.line}
    end
    return parsePrimary()
end

parseExpression = function(minPrec)
    minPrec = minPrec or 1
    local left = parseUnary()
    while true do
        local op = peek().value
        local prec = precedence[op]
        if not prec or prec < minPrec then break end
        take()
        local right = parseExpression(prec + (op == "^" and 0 or 1))
        left = {kind = "binary", op = op, left = left, right = right, line = left.line}
    end
    return left
end

local function parseParameters()
    local params = {}
    expect("(")
    if not is(")") then
        repeat
            params[#params + 1] = expectIdentifier("parameter").value
            if not is(",") then break end
            take()
        until false
    end
    expect(")")
    return params
end

parseBlock = function(ending)
    if ending == "}" then expect("{") else expect("do") end
    local statements = {}
    while not is(ending) and peek().kind ~= "eof" do
        statements[#statements + 1] = parseStatement()
    end
    if peek().kind == "eof" then fail("Expected '" .. ending .. "' before end of file", peek().line) end
    expect(ending)
    return {kind = "block", statements = statements}
end

parseBody = function()
    if is("{") then return parseBlock("}") end
    if is("do") then return parseBlock("end") end
    return {kind = "block", statements = {parseStatement()}}
end

local function parseFunctionDeclaration(returnType, isLocal)
    local name = expectIdentifier("function name").value
    local params = parseParameters()
    return {
        kind = "functionDeclare",
        name = name,
        params = params,
        returnType = returnType,
        isLocal = isLocal or false,
        body = parseBody(),
    }
end

local function parseCondition()
    if is("(") then
        take()
        local condition = parseExpression()
        expect(")")
        return condition
    end
    return parseExpression()
end

local function parseIf()
    expect("if")
    local branches = {{condition = parseCondition(), body = parseBody()}}
    while is("elseif") or is("else") do
        if is("elseif") then
            take()
            branches[#branches + 1] = {condition = parseCondition(), body = parseBody()}
        else
            take()
            branches[#branches + 1] = {condition = nil, body = parseBody()}
            break
        end
    end
    return {kind = "if", branches = branches}
end

local function parseWhile()
    expect("while")
    return {kind = "while", condition = parseCondition(), body = parseBody()}
end

local function parseRepeat()
    expect("repeat")
    local statements = {}
    while not is("until") and peek().kind ~= "eof" do
        statements[#statements + 1] = parseStatement()
    end
    expect("until")
    return {kind = "repeat", body = {kind = "block", statements = statements}, condition = parseExpression()}
end

local function parseDoWhile()
    expect("do")
    local body
    if is("{") then
        body = parseBlock("}")
    else
        local statements = {}
        while not is("while") and peek().kind ~= "eof" do
            statements[#statements + 1] = parseStatement()
        end
        body = {kind = "block", statements = statements}
    end
    expect("while")
    local condition = parseCondition()
    if is(";") then take() end
    return {kind = "doWhile", body = body, condition = condition}
end

local function parseFor()
    expect("for")
    if is("(") then
        take()
        local init
        if not is(";") then
            -- Parse the initializer without consuming the for-header separator twice.
            if is("int") or is("double") or is("bool") or is("std::string") or is("local") then
                local typeToken = take()
                local name = expectIdentifier("variable name").value
                local value
                if is("=") then take(); value = parseExpression() end
                init = {kind = "declare", typeName = typeToken.value, name = name, value = value}
            else
                local lhs = parseExpression()
                if is("=") or is("+=") or is("-=") or is("*=") or is("/=") then
                    local op = take().value
                    init = {kind = "assign", target = lhs, op = op, value = parseExpression()}
                else
                    init = {kind = "expression", value = lhs}
                end
            end
        end
        expect(";")
        local condition
        if not is(";") then condition = parseExpression() end
        expect(";")
        local step
        if not is(")") then
            local lhs = parseExpression()
            if is("=") or is("+=") or is("-=") or is("*=") or is("/=") then
                local op = take().value
                step = {kind = "assign", target = lhs, op = op, value = parseExpression()}
            else
                step = {kind = "expression", value = lhs}
            end
        end
        expect(")")
        return {kind = "cfor", init = init, condition = condition, step = step, body = parseBody()}
    end

    local names = {expectIdentifier("loop variable").value}
    while is(",") do
        take()
        names[#names + 1] = expectIdentifier("loop variable").value
    end
    expect("in")
    local iterator = parseExpression()
    return {kind = "genericFor", names = names, iterator = iterator, body = parseBody()}
end

parseStatement = function()
    local token = peek()
    local word = token.value

    if word == ";" then take(); return {kind = "empty"} end
    if word == "{" then return parseBlock("}") end
    if word == "if" then return parseIf() end
    if word == "while" then return parseWhile() end
    if word == "repeat" then return parseRepeat() end
    if word == "do" then return parseDoWhile() end
    if word == "for" then return parseFor() end

    if word == "function" then
        take()
        return parseFunctionDeclaration(nil, false)
    end

    if word == "local" then
        take()
        if is("function") then
            take()
            return parseFunctionDeclaration(nil, true)
        end
        local name = expectIdentifier("local variable name").value
        local value
        if is("=") then take(); value = parseExpression() end
        if is(";") then take() end
        return {kind = "declare", typeName = "local", name = name, value = value}
    end

    -- IMPORTANT FIX: recognize typed function declarations BEFORE typed variables.
    -- This is what fixes `int main() { ... }` and the unexpected `(` parser error.
    if word == "int" or word == "short" or word == "long" or word == "float"
    or word == "double" or word == "bool" or word == "char"
    or word == "string" or word == "std::string" or word == "instance" then
        local typeToken = take()
        local nameToken = expectIdentifier("declaration name")
        if is("(") then
            local params = parseParameters()
            return {
                kind = "functionDeclare",
                name = nameToken.value,
                params = params,
                returnType = typeToken.value,
                body = parseBody(),
            }
        end
        local value
        if is("=") then take(); value = parseExpression() end
        if is(";") then take() end
        return {kind = "declare", typeName = typeToken.value, name = nameToken.value, value = value}
    end

    if word == "return" then
        take()
        local value
        if not is(";") and not is("}") and not is("end") and peek().kind ~= "eof" then
            value = parseExpression()
        end
        if is(";") then take() end
        return {kind = "return", value = value}
    end

    if word == "break" or word == "continue" then
        take()
        if is(";") then take() end
        return {kind = word}
    end

    if word == "std::cout" then
        take()
        expect("<<")
        local parts = {}
        repeat
            parts[#parts + 1] = parseExpression()
            if is("<<") then take() else break end
        until false
        if is(";") then take() end
        return {kind = "cout", parts = parts}
    end

    local left = parseExpression()
    if is("=") or is("+=") or is("-=") or is("*=") or is("/=") then
        local op = take().value
        local right = parseExpression()
        if is(";") then take() end
        return {kind = "assign", target = left, op = op, value = right}
    end
    if is(";") then take() end
    return {kind = "expression", value = left}
end

local program = {}
while peek().kind ~= "eof" do
    if is(";") then
        take()
    else
        local before = pos
        program[#program + 1] = parseStatement()
        if pos == before then fail("Parser made no progress", peek().line) end
    end
end

----------------------------------------------------------------
-- ENVIRONMENTS
----------------------------------------------------------------
local function environment(parent)
    return {values = {}, types = {}, declared = {}, parent = parent}
end

local global = environment(nil)

local function findEnv(env, name)
    if env.declared[name] then return env end
    if env.parent then return findEnv(env.parent, name) end
    return nil
end

local function get(env, name)
    local owner = findEnv(env, name)
    if owner then return owner.values[name] end
    if MAINVM_SHARED_GLOBALS[name] ~= nil then return MAINVM_SHARED_GLOBALS[name] end

    local builtins = {
        game = game,
        workspace = workspace,
        math = math,
        print = print,
        warn = warn,
        pairs = pairs,
        ipairs = ipairs,
        next = next,
        type = type,
        typeof = typeof,
        tostring = tostring,
        tonumber = tonumber,
        select = select,
        table = table,
        string = string,
        Vector3 = Vector3,
        Vector2 = Vector2,
        UDim = UDim,
        UDim2 = UDim2,
        CFrame = CFrame,
        Color3 = Color3,
        CLib = CLib,
        getgenv = function() return MAINVM_SHARED_GLOBALS end,
    }
    return builtins[name]
end

local function declare(env, name, value, typeName)
    env.values[name] = value
    env.types[name] = typeName or "local"
    env.declared[name] = true
end

local function set(env, name, value)
    local owner = findEnv(env, name)
    if not owner then MAINVM_SHARED_GLOBALS[name] = value; return end
    local expected = owner.types[name]
    local actual = typeof(value)

    if expected == "int" and (type(value) ~= "number" or value % 1 ~= 0) then
        fail("Type mismatch assigning " .. name .. " (expected int)")
    elseif expected == "double" and type(value) ~= "number" then
        fail("Type mismatch assigning " .. name .. " (expected double)")
    elseif expected == "bool" and type(value) ~= "boolean" then
        fail("Type mismatch assigning " .. name .. " (expected bool)")
    elseif expected == "std::string" and type(value) ~= "string" then
        fail("Type mismatch assigning " .. name .. " (expected std::string)")
    elseif expected == "instance" and actual ~= "Instance" then
        fail("Type mismatch assigning " .. name .. " (expected Instance)")
    end
    owner.values[name] = value
end

----------------------------------------------------------------
-- LIBRARIES
----------------------------------------------------------------
local CMath = {
    sqrt = math.sqrt, pow = math.pow, abs = math.abs, floor = math.floor,
    ceil = math.ceil, sin = math.sin, cos = math.cos, tan = math.tan,
    asin = math.asin, acos = math.acos, atan = math.atan, exp = math.exp,
    log = math.log, min = math.min, max = math.max,
    round = function(x) return x >= 0 and math.floor(x + 0.5) or math.ceil(x - 0.5) end,
    log10 = function(x) return math.log(x) / math.log(10) end,
    fmod = function(x, y) return x % y end,
}

local InstanceLibrary = {}
InstanceLibrary.new = function(className, parent)
    if not VM.includes.instance then fail("Missing #include <instance>") end
    if type(className) ~= "string" then fail("instance::new expects a class name") end
    if parent ~= nil and typeof(parent) ~= "Instance" then fail("Parent must be an Instance or nil") end
    local ok, result = pcall(function()
        local object = Instance.new(className)
        if parent then object.Parent = parent end
        return object
    end)
    if not ok then fail("Instance creation failed: " .. tostring(result)) end
    return result
end

-- Core Roblox datatype constructors exposed by #include <CLib>.
local CLib = {
    Vector3 = Vector3,
    Vector2 = Vector2,
    UDim = UDim,
    UDim2 = UDim2,
    CFrame = CFrame,
    Color3 = Color3,
}

local ENDL, COUT = {}, {}

----------------------------------------------------------------
-- EVALUATOR
----------------------------------------------------------------
local eval
local executeBlock -- forward declaration; required for closures/functions

local function getMember(object, name)
    if object == nil then fail("Cannot access property '" .. name .. "' of nil") end
    if type(object) == "table" then return object[name] end
    if typeof(object) == "Instance" then
        local ok, result = pcall(function()
            local property = object[name]
            if property ~= nil then return property end
            return object:FindFirstChild(name)
        end)
        if ok then return result end
        fail("Cannot access member: " .. name)
    end
    local ok, result = pcall(function() return object[name] end)
        if ok then return result end
        fail("Invalid member access: " .. name)
    end

    local function setMember(object, name, value)
        if typeof(object) == "Instance" or type(object) == "table" then
            object[name] = value
        else
            fail("Cannot assign a member on this value")
        end
    end

    local function callFunction(fn, args)
        if type(fn) == "function" then
            return fn(table.unpack(args))
        end
        if type(fn) ~= "table" or fn.kind ~= "functionValue" then
            fail("Attempt to call a non-function")
        end
        local callEnv = environment(fn.closure)
        for i, name in ipairs(fn.params) do
            declare(callEnv, name, args[i], "local")
        end
        local result = fn.execute(callEnv)
        if type(result) == "table" and result.kind == "return" then
            return result.value
        end
        return result
    end

    eval = function(node, env)
        if node.kind == "literal" then
            return node.value
        elseif node.kind == "variable" then
            local name = node.name
            if name == "std::endl" or name == "endl" then return ENDL end
            if name == "std::cout" then return COUT end
            if name:sub(1, 5) == "std::" then
                local fnName = name:sub(6)
                if CMath[fnName] then
                    if not VM.includes.cmath then fail("Missing #include <cmath>", node.line) end
                    return CMath[fnName]
                end
            end
            if name == "instance::new" then
                if not VM.includes.instance then fail("Missing #include <instance>", node.line) end
                return InstanceLibrary.new
            end
            local qualified = {
                ["Vector3::new"] = Vector3.new,
                ["Vector2::new"] = Vector2.new,
                ["UDim::new"] = UDim.new,
                ["UDim2::new"] = UDim2.new,
                ["CFrame::new"] = CFrame.new,
                ["Color3::new"] = Color3.new,
                ["Color3::fromRGB"] = Color3.fromRGB,
                ["Color3::fromHSV"] = Color3.fromHSV,
            }
            if qualified[name] then
                if not VM.includes.CLib then fail("Missing Library", node.line) end
                return qualified[name]
            end
            if name == "CLib" or name == "Vector3" or name == "Vector2"
            or name == "UDim" or name == "UDim2" or name == "CFrame"
            or name == "Color3" then
                if not VM.includes.CLib then fail("Missing #include <CLib>", node.line) end
            end
            return get(env, name)
        elseif node.kind == "table" then
            local result, nextIndex = {}, 1
            for _, item in ipairs(node.items) do
                local value = eval(item.value, env)
                if item.key ~= nil then
                    local key = type(item.key) == "table" and eval(item.key, env) or item.key
                    result[key] = value
                else
                    result[nextIndex] = value
                    nextIndex += 1
                end
            end
            return result
        elseif node.kind == "function" then
            return {
                kind = "functionValue", params = node.params, closure = env,
                execute = function(callEnv) return executeBlock(node.body, callEnv) end,
            }
        elseif node.kind == "member" then
            return getMember(eval(node.object, env), node.name)
        elseif node.kind == "index" then
            local object = eval(node.object, env)
            if object == nil then fail("Attempt to index nil", node.line) end
            return object[eval(node.index, env)]
        elseif node.kind == "call" then
            local fn = eval(node.callee, env)
            local args = {}
            for _, arg in ipairs(node.args) do args[#args + 1] = eval(arg, env) end
            return callFunction(fn, args)
        elseif node.kind == "methodCall" then
            local object = eval(node.object, env)
            if object == nil then fail("Cannot call " .. node.name .. " on nil", node.line) end
            local fn = getMember(object, node.name)
            if type(fn) ~= "function" then fail(node.name .. " is not a method", node.line) end
            local args = {object}
            for _, arg in ipairs(node.args) do args[#args + 1] = eval(arg, env) end
            return fn(table.unpack(args))
        elseif node.kind == "unary" then
            local value = eval(node.value, env)
            if node.op == "-" then return -value end
            if node.op == "+" then return value end
            if node.op == "!" or node.op == "not" then return not value end
        elseif node.kind == "postfix" then
            local target = node.target
            if target.kind ~= "variable" then fail("Increment/decrement requires a variable", node.line) end
            local old = get(env, target.name)
            if type(old) ~= "number" then fail("Increment/decrement requires a number", node.line) end
            set(env, target.name, old + (node.op == "++" and 1 or -1))
            return old
        elseif node.kind == "binary" then
            local left = eval(node.left, env)
            if node.op == "&&" or node.op == "and" then
                return left and eval(node.right, env)
            elseif node.op == "||" or node.op == "or" then
                return left or eval(node.right, env)
            end
            local right = eval(node.right, env)
            local op = node.op

            -- Allow game/Workspace slash navigation: game/Workspace/Part.
            if op == "/" and node.right.kind == "variable" then
                local childName = node.right.name
                if left == game then
                    if childName == "Workspace" or childName == "workspace" then return workspace end
                    if childName == "Players" then return game:GetService("Players") end
                    if childName == "ReplicatedStorage" then return game:GetService("ReplicatedStorage") end
                    if childName == "ServerStorage" then return game:GetService("ServerStorage") end
                    if childName == "Lighting" then return game:GetService("Lighting") end
                    if childName == "StarterGui" then return game:GetService("StarterGui") end
                    if childName == "StarterPack" then return game:GetService("StarterPack") end
                    if childName == "SoundService" then return game:GetService("SoundService") end
                    local ok, service = pcall(function() return game:GetService(childName) end)
                        if ok and service then return service end
                    end
                    if typeof(left) == "Instance" then
                        local child = left:FindFirstChild(childName)
                        if child then return child end
                        fail("Could not find '" .. childName .. "' under " .. left:GetFullName(), node.line)
                    end
                end

                if op == "+" then
                    if type(left) == "string" or type(right) == "string" then
                        return tostring(left) .. tostring(right)
                    end
                    return left + right
                elseif op == "-" then return left - right
            elseif op == "*" then return left * right
        elseif op == "/" then return left / right
    elseif op == "%" then return left % right
elseif op == "^" then return left ^ right
elseif op == "==" then return left == right
elseif op == "!=" then return left ~= right
elseif op == ">" then return left > right
elseif op == "<" then return left < right
elseif op == ">=" then return left >= right
elseif op == "<=" then return left <= right
end
end
fail("Unknown expression node: " .. tostring(node.kind), node.line)
end

----------------------------------------------------------------
-- EXECUTION
----------------------------------------------------------------
local executeStatement
local function assignTarget(target, value, env)
    if target.kind == "variable" then
        set(env, target.name, value)
    elseif target.kind == "member" then
        setMember(eval(target.object, env), target.name, value)
    elseif target.kind == "index" then
        local object = eval(target.object, env)
        object[eval(target.index, env)] = value
    else
        fail("Invalid assignment target", target.line)
    end
end

local function truth(value)
    return value ~= false and value ~= nil
end

executeBlock = function(block, env)
    local scope = environment(env)
    for _, statement in ipairs(block.statements) do
        VM.steps += 1
        if VM.steps > VM.maxSteps then fail("Maximum execution steps exceeded") end
        local signal = executeStatement(statement, scope)
        if signal then return signal end
    end
    return nil
end

executeStatement = function(node, env)
    local kind = node.kind
    if kind == "empty" then
        return nil
    elseif kind == "block" then
        return executeBlock(node, env)
    elseif kind == "declare" then
        local value
        if node.value then value = eval(node.value, env) end
        local typeName = node.typeName
        if typeName == "short" or typeName == "long" then typeName = "int" end
        if typeName == "float" then typeName = "double" end
        if typeName == "string" or typeName == "char" then typeName = "std::string" end
        if typeName == "local" then
            local detected = typeof(value)
            if detected == "number" then typeName = value % 1 == 0 and "int" or "double"
        elseif detected == "string" then typeName = "std::string"
    elseif detected == "boolean" then typeName = "bool"
elseif detected == "Instance" then typeName = "instance"
else typeName = "local" end
end
if typeName == "std::string" and type(value) ~= "string" then fail("std::string requires a string value") end
if typeName == "instance" and typeof(value) ~= "Instance" then fail("instance requires an Instance value") end
if typeName == "int" and (type(value) ~= "number" or value % 1 ~= 0) then fail("int requires an integer") end
if typeName == "double" and type(value) ~= "number" then fail("double requires a number") end
if typeName == "bool" and type(value) ~= "boolean" then fail("bool requires a boolean") end
declare(env, node.name, value, typeName)
elseif kind == "assign" then
    local value = eval(node.value, env)
    if node.op ~= "=" then
        local old
        if node.target.kind == "variable" then old = get(env, node.target.name)
    else old = eval(node.target, env) end
    local operators = {
        ["+="] = function(a,b) return a+b end,
        ["-="] = function(a,b) return a-b end,
        ["*="] = function(a,b) return a*b end,
        ["/="] = function(a,b) return a/b end,
    }
    value = operators[node.op](old, value)
end
assignTarget(node.target, value, env)
elseif kind == "expression" then
    eval(node.value, env)
elseif kind == "cout" then
    local buffer = ""
    for _, part in ipairs(node.parts) do
        local value = eval(part, env)
        if value == ENDL then buffer ..= "\n"
    elseif value == nil then buffer ..= "nil"
else buffer ..= tostring(value) end
end
VM.output[#VM.output + 1] = buffer
print(buffer)
elseif kind == "if" then
    for _, branch in ipairs(node.branches) do
        if branch.condition == nil or truth(eval(branch.condition, env)) then
            return executeBlock(branch.body, env)
        end
    end
elseif kind == "return" then
    local value
    if node.value then value = eval(node.value, env) end
    return {kind = "return", value = value}
elseif kind == "break" or kind == "continue" then
    return {kind = kind}
elseif kind == "functionDeclare" then
    local fn = {
        kind = "functionValue", params = node.params, closure = env,
        execute = function(callEnv) return executeBlock(node.body, callEnv) end,
    }
    declare(env, node.name, fn, "local")
elseif kind == "while" then
    while truth(eval(node.condition, env)) do
        local signal = executeBlock(node.body, env)
        if signal and signal.kind == "break" then break end
        if signal and signal.kind == "return" then return signal end
    end
elseif kind == "doWhile" then
    repeat
        local signal = executeBlock(node.body, env)
        if signal and signal.kind == "break" then break end
        if signal and signal.kind == "return" then return signal end
    until not truth(eval(node.condition, env))
elseif kind == "repeat" then
    repeat
        local signal = executeBlock(node.body, env)
        if signal and signal.kind == "break" then break end
        if signal and signal.kind == "return" then return signal end
    until truth(eval(node.condition, env))
elseif kind == "cfor" then
    if node.init then executeStatement(node.init, env) end
    while node.condition == nil or truth(eval(node.condition, env)) do
        local signal = executeBlock(node.body, env)
        if signal and signal.kind == "break" then break end
        if signal and signal.kind == "return" then return signal end
        if node.step then executeStatement(node.step, env) end
    end
elseif kind == "genericFor" then
    local iterator = eval(node.iterator, env)
    local iter, state, control
    if type(iterator) == "table" then
        iter, state, control = iterator[1], iterator[2], iterator[3]
    elseif type(iterator) == "function" then
        iter = iterator
    end
    if type(iter) ~= "function" then fail("Invalid generic for iterator") end
    while true do
        local values = {iter(state, control)}
        control = values[1]
        if control == nil then break end
        local loopEnv = environment(env)
        for i, name in ipairs(node.names) do declare(loopEnv, name, values[i], "local") end
        local signal = executeBlock(node.body, loopEnv)
        if signal and signal.kind == "break" then break end
        if signal and signal.kind == "return" then return signal end
    end
end
return nil
end

----------------------------------------------------------------
-- ITERATOR HELPERS
----------------------------------------------------------------
global.values.pairs = function(t)
    local iterator, state, control = pairs(t)
    return {iterator, state, control}
end
global.values.ipairs = function(t)
    local iterator, state, control = ipairs(t)
    return {iterator, state, control}
end
global.values.next = function(t, key)
    return {next, t, key}
end
global.declared.pairs = true
global.declared.ipairs = true
global.declared.next = true
global.types.pairs = "local"
global.types.ipairs = "local"
global.types.next = "local"

----------------------------------------------------------------
-- REGISTER TOP-LEVEL FUNCTIONS, THEN RUN main()
----------------------------------------------------------------
local mainStatement
for _, statement in ipairs(program) do
    if statement.kind == "functionDeclare" then
        local fn = {
            kind = "functionValue",
            params = statement.params,
            closure = global,
            execute = function(callEnv) return executeBlock(statement.body, callEnv) end,
        }
        declare(global, statement.name, fn, "local")
        if statement.name == "main" then mainStatement = statement end
    end
end

if not mainStatement then fail("Missing int main()") end
local mainFn = get(global, "main")
local result = callFunction(mainFn, {})
if type(result) == "table" and result.kind == "return" then
    VM.exitCode = result.value
else
    VM.exitCode = 0
end
return VM.exitCode, VM.output
end

----------------------------------------------------------------
-- EXAMPLE
----------------------------------------------------------------
local ExitCode, Output = MainVM(Source)
_G.MainVM = MainVM
return ExitCode, Output
