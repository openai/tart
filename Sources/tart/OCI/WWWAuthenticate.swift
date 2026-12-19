import Foundation

// WWW-Authenticate header parser based on details from RFCs[1][2]
///
// [1]: https://www.rfc-editor.org/rfc/rfc2617#section-3.2.1
// [2]: https://www.rfc-editor.org/rfc/rfc6750#section-3
class WWWAuthenticate {
  var scheme: String
  var kvs: Dictionary<String, String> = Dictionary()

  init(rawHeaderValue: String) throws {
    let splits = rawHeaderValue.split(separator: " ", maxSplits: 1)

    if splits.count == 2 {
      scheme = String(splits[0])
    } else {
      throw RegistryError.MalformedHeader(why: "WWW-Authenticate header should consist of two parts: "
        + "scheme and directives")
    }

    let rawDirectives = contextAwareCommaSplit(rawDirectives: String(splits[1]))

    try rawDirectives.forEach { sequence in
      let parts = sequence.split(separator: "=", maxSplits: 1)
      if parts.count != 2 {
        throw RegistryError.MalformedHeader(why: "Each WWW-Authenticate header directive should be in the form of "
          + "key=value or key=\"value\"")
      }

      // Directives can be surrounded by optional whitespace[1],
      // and their names are case-insensitive[2]
      //
      // [1]: https://www.rfc-editor.org/rfc/rfc7235#section-4.1
      // [2]: https://www.rfc-editor.org/rfc/rfc7235#section-2.1
      let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
      var value = parts[1].trimmingCharacters(in: .whitespaces)
      if value.count >= 2 && value.first == "\"" && value.last == "\"" {
        var decodedValue = ""
        var isEscaped = false

        // Decode quoted-pairs in quoted-string values (RFC 7230 section 3.2.6).
        for ch in value.dropFirst().dropLast() {
          if isEscaped {
            decodedValue.append(ch)
            isEscaped = false
          } else if ch == "\\" {
            isEscaped = true
          } else {
            decodedValue.append(ch)
          }
        }

        if isEscaped {
          decodedValue.append("\\")
        }

        value = decodedValue
      } else {
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
      }

      kvs[key] = value
    }
  }

  private func contextAwareCommaSplit(rawDirectives: String) -> Array<String> {
    var result: Array<String> = Array()
    var inQuotation: Bool = false
    var isEscaped: Bool = false
    var accumulator: Array<Character> = Array()

    for ch in rawDirectives {
      if ch == "," && !inQuotation {
        result.append(String(accumulator))
        accumulator.removeAll()
        continue
      }

      accumulator.append(ch)

      if isEscaped {
        isEscaped = false
      } else if inQuotation && ch == "\\" {
        isEscaped = true
      } else if ch == "\"" {
        inQuotation.toggle()
      }
    }

    if !accumulator.isEmpty {
      result.append(String(accumulator))
    }

    return result
  }
}
