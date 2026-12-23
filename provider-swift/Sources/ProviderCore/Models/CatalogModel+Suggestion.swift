extension CatalogModel {
    /// Whether the catalog asks for more Macs like this one to serve the model:
    /// a rule of `metadata["suggested_for"]` names its whole chip name and at
    /// most its unified memory. The coordinator validates the list; a rule this
    /// build cannot read suggests the model to nobody.
    public func isSuggested(chipName: String, memoryGb: UInt64) -> Bool {
        guard case .array(let rules)? = metadata?["suggested_for"] else { return false }
        return rules.contains { rule in
            guard case .object(let fields) = rule,
                case .array(let chips)? = fields.first(where: { $0.0 == "chips" })?.1,
                case .int(let minimum)? = fields.first(where: { $0.0 == "min_memory_gb" })?.1,
                let needed = UInt64(exactly: minimum), needed > 0
            else { return false }
            return memoryGb >= needed && chips.contains(.string(chipName))
        }
    }
}
