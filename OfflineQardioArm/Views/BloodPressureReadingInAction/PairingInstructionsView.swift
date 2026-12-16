//
//  PairingInstructionsView.swift
//  OfflineQardioArm
//
//  Shown when the cuff rejects commands because it is not paired with this device.
//  The QardioArm only accepts a new pairing after it is put into pairing mode by
//  pressing the button behind the LED hole; otherwise it answers iOS's pairing
//  request with "Pairing Not Supported" and iOS gives up without showing a prompt.
//

import SwiftUI

struct PairingInstructionsView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Your QardioArm needs to pair with this device", systemImage: "link.badge.plus")
                .font(.subheadline.bold())
                .foregroundStyle(.orange)
            Text("1. Keep this app open and the cuff switched on.")
            Text("2. Push a pin or paperclip into the small LED hole on the cuff until it flashes green a few times.")
            Text("3. When a Bluetooth Pairing Request appears, tap Pair.")
            Text("4. Tap Get Reading again.")
            Text("Resetting the cuff this way may mean other phones or tablets need to pair again.")
                .foregroundStyle(.secondary)
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#Preview {
    PairingInstructionsView()
        .padding()
}
