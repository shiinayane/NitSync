import Foundation

/// Names for input-select (VCP 0x60) values. The standard ones are from MCCS 2.2; USB-C has
/// no standard value, 0x1B is Dell's (also what m1ddc uses).
enum InputSource {
    private static let families: [(name: String, values: [Int])] = [
        ("VGA", [0x01, 0x02]),
        ("DVI", [0x03, 0x04]),
        ("DisplayPort", [0x0F, 0x10]),
        ("HDMI", [0x11, 0x12]),
        ("USB-C", [0x1B]),
    ]

    /// "HDMI 1" when the monitor lists more than one input of that kind, else just "HDMI".
    static func name(_ value: Int, among all: [Int]) -> String {
        guard let family = families.first(where: { $0.values.contains(value) }),
              let index = family.values.firstIndex(of: value) else {
            return L("Input %@", String(format: "0x%02X", value))
        }
        return family.values.filter(all.contains).count > 1 ? "\(family.name) \(index + 1)" : family.name
    }
}
