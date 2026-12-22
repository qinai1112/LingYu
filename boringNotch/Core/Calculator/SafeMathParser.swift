import Foundation

// MARK: - Crash-Free Recursive Descent Math Parser

enum SafeMathError: Error {
    case syntax
    case divideByZero
}

struct SafeMathParser {
    private let chars: [Character]
    private var idx: Int = 0

    init(_ input: String) {
        self.chars = Array(input)
    }

    mutating func parseFullExpression() throws -> Double {
        let value = try parseAdditive()
        skipSpaces()
        guard idx == chars.count else { throw SafeMathError.syntax }
        return value
    }

    private mutating func skipSpaces() {
        while idx < chars.count && chars[idx].isWhitespace {
            idx += 1
        }
    }

    private mutating func parseAdditive() throws -> Double {
        var lhs = try parseMultiplicative()
        while true {
            skipSpaces()
            guard idx < chars.count else { break }
            let op = chars[idx]
            if op == "+" || op == "-" {
                idx += 1
                let (rhs, isPercent) = try parseMultiplicativeWithPercentFlag()
                if isPercent {
                    // Intuitive discount / tax math: 2999 - 15% => 2999 * (1 - 0.15)
                    lhs = (op == "+") ? lhs * (1.0 + rhs) : lhs * (1.0 - rhs)
                } else {
                    lhs = (op == "+") ? (lhs + rhs) : (lhs - rhs)
                }
            } else {
                break
            }
        }
        return lhs
    }

    private mutating func parseMultiplicative() throws -> Double {
        let (val, _) = try parseMultiplicativeWithPercentFlag()
        return val
    }

    private mutating func parseMultiplicativeWithPercentFlag() throws -> (Double, Bool) {
        var (lhs, lhsPercent) = try parsePowerWithPercentFlag()
        var isSimplePercent = lhsPercent
        while true {
            skipSpaces()
            guard idx < chars.count else { break }
            let op = chars[idx]
            if op == "*" || op == "/" {
                idx += 1
                let (rhs, _) = try parsePowerWithPercentFlag()
                if op == "/" {
                    if abs(rhs) < 1e-15 { throw SafeMathError.divideByZero }
                    lhs /= rhs
                } else {
                    lhs *= rhs
                }
                isSimplePercent = false
            } else {
                break
            }
        }
        return (lhs, isSimplePercent)
    }

    private mutating func parsePowerWithPercentFlag() throws -> (Double, Bool) {
        var (base, isPercent) = try parseUnaryWithPercentFlag()
        skipSpaces()
        if idx < chars.count && chars[idx] == "^" {
            idx += 1
            let (exp, _) = try parsePowerWithPercentFlag()
            base = pow(base, exp)
            isPercent = false
        }
        return (base, isPercent)
    }

    private mutating func parseUnaryWithPercentFlag() throws -> (Double, Bool) {
        skipSpaces()
        guard idx < chars.count else { throw SafeMathError.syntax }
        if chars[idx] == "+" {
            idx += 1
            return try parseUnaryWithPercentFlag()
        }
        if chars[idx] == "-" {
            idx += 1
            let (val, pct) = try parseUnaryWithPercentFlag()
            return (-val, pct)
        }
        return try parsePostfixWithPercentFlag()
    }

    private mutating func parsePostfixWithPercentFlag() throws -> (Double, Bool) {
        var value = try parsePrimary()
        var hadPercent = false
        while true {
            skipSpaces()
            if idx < chars.count && chars[idx] == "%" {
                idx += 1
                value /= 100.0
                hadPercent = true
            } else {
                break
            }
        }
        return (value, hadPercent)
    }

    private mutating func parsePrimary() throws -> Double {
        skipSpaces()
        guard idx < chars.count else { throw SafeMathError.syntax }

        if chars[idx] == "(" {
            idx += 1
            let inner = try parseAdditive()
            skipSpaces()
            guard idx < chars.count && chars[idx] == ")" else { throw SafeMathError.syntax }
            idx += 1
            return inner
        }

        if chars[idx].isNumber || chars[idx] == "." {
            return try parseNumber()
        }

        if chars[idx].isLetter {
            return try parseIdentifierOrFunction()
        }

        throw SafeMathError.syntax
    }

    private mutating func parseNumber() throws -> Double {
        let start = idx
        var sawDot = false
        var sawDigit = false
        while idx < chars.count {
            let c = chars[idx]
            if c.isNumber {
                sawDigit = true
                idx += 1
            } else if c == "." && !sawDot {
                sawDot = true
                idx += 1
            } else {
                break
            }
        }
        // Scientific notation e.g. 1.5e6 or 2e-3
        if sawDigit && idx < chars.count && (chars[idx] == "e" || chars[idx] == "E") {
            let saved = idx
            idx += 1
            if idx < chars.count && (chars[idx] == "+" || chars[idx] == "-") {
                idx += 1
            }
            var expDigits = 0
            while idx < chars.count && chars[idx].isNumber {
                expDigits += 1
                idx += 1
            }
            if expDigits == 0 {
                idx = saved
            }
        }
        guard sawDigit, let num = Double(String(chars[start..<idx])) else {
            throw SafeMathError.syntax
        }
        return num
    }

    private mutating func parseIdentifierOrFunction() throws -> Double {
        let start = idx
        while idx < chars.count && chars[idx].isLetter {
            idx += 1
        }
        let name = String(chars[start..<idx]).lowercased()
        if name == "pi" { return Double.pi }
        if name == "e" { return M_E }

        skipSpaces()
        guard idx < chars.count && chars[idx] == "(" else { throw SafeMathError.syntax }
        idx += 1
        let arg = try parseAdditive()
        skipSpaces()
        guard idx < chars.count && chars[idx] == ")" else { throw SafeMathError.syntax }
        idx += 1

        switch name {
        case "sqrt":
            guard arg >= 0 else { throw SafeMathError.syntax }
            return sqrt(arg)
        case "abs": return abs(arg)
        case "round": return arg.rounded()
        case "floor": return floor(arg)
        case "ceil": return ceil(arg)
        case "sin": return sin(arg)
        case "cos": return cos(arg)
        case "tan": return tan(arg)
        case "log", "log10":
            guard arg > 0 else { throw SafeMathError.syntax }
            return log10(arg)
        case "ln":
            guard arg > 0 else { throw SafeMathError.syntax }
            return log(arg)
        default:
            throw SafeMathError.syntax
        }
    }
}
