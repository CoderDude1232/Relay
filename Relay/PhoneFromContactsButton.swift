//
//  PhoneFromContactsButton.swift
//  Relay
//
//  A small button beside a phone number field that opens the system contact
//  picker, so people can tap the number on their own card instead of typing
//  it. The picker runs outside the app: it needs no Contacts access, and only
//  the number tapped comes back.
//

import Contacts
import ContactsUI
import SwiftUI

struct PhoneFromContactsButton: View {
    var tint: Color = .accentColor
    /// The number picked: its country (when one Relay knows) and the national digits.
    let onPick: (PhoneNumbers.Country?, String) -> Void

    var body: some View {
        Button {
            PhoneContactPicker.present { raw in
                guard let e164 = PhoneNumbers.e164(raw) else {
                    onPick(nil, raw.filter(\.isNumber))
                    return
                }
                let country = PhoneNumbers.countries
                    .filter { e164.dropFirst().hasPrefix($0.callingCode) }
                    .max { $0.callingCode.count < $1.callingCode.count }
                let national = country.map { String(e164.dropFirst(1 + $0.callingCode.count)) } ?? e164
                onPick(country, national)
            }
        } label: {
            Image(systemName: "person.crop.circle")
                .font(.title3)
                .foregroundStyle(tint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Fill from Contacts")
    }
}

/// Presents CNContactPickerViewController from UIKit: shown as a SwiftUI sheet
/// it dismisses itself and leaves an empty sheet behind.
private final class PhoneContactPicker: NSObject, CNContactPickerDelegate {
    private static var current: PhoneContactPicker?
    private let onPick: (String) -> Void

    private init(onPick: @escaping (String) -> Void) { self.onPick = onPick }

    static func present(onPick: @escaping (String) -> Void) {
        guard let root = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow?.rootViewController }).first
        else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        let delegate = PhoneContactPicker(onPick: onPick)
        current = delegate
        let picker = CNContactPickerViewController()
        picker.delegate = delegate
        picker.displayedPropertyKeys = [CNContactPhoneNumbersKey]
        picker.predicateForEnablingContact = NSPredicate(format: "phoneNumbers.@count > 0")
        // Tapping a contact with one number picks it; with several, shows them.
        picker.predicateForSelectionOfContact = NSPredicate(format: "phoneNumbers.@count == 1")
        top.present(picker, animated: true)
    }

    func contactPicker(_ picker: CNContactPickerViewController, didSelect contactProperty: CNContactProperty) {
        if let number = contactProperty.value as? CNPhoneNumber { onPick(number.stringValue) }
        Self.current = nil
    }

    func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) {
        if let number = contact.phoneNumbers.first?.value { onPick(number.stringValue) }
        Self.current = nil
    }

    func contactPickerDidCancel(_ picker: CNContactPickerViewController) {
        Self.current = nil
    }
}
