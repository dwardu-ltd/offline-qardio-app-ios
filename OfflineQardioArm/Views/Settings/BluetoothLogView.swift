//
//  BluetoothLogView.swift
//  OfflineQardioArm
//
//  Shows the in-app Bluetooth diagnostic log so connection problems can be
//  captured and shared from a real device without Xcode attached.
//

import SwiftUI

struct BluetoothLogView: View {
    @ObservedObject var bluetoothController: BluetoothController = BluetoothController.shared

    private var logText: String {
        bluetoothController.debugLog.joined(separator: "\n")
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(bluetoothController.debugLog.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .id(index)
                    }
                }
                .padding(.horizontal)
            }
            .onChange(of: bluetoothController.debugLog.count) { _, newCount in
                if newCount > 0 {
                    proxy.scrollTo(newCount - 1, anchor: .bottom)
                }
            }
        }
        .navigationTitle("Bluetooth Log")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                ShareLink(item: logText) {
                    Image(systemName: "square.and.arrow.up")
                }
                Menu {
                    Button("Reconnect") {
                        bluetoothController.disconnectPeripheral()
                        bluetoothController.scanForPeripherals()
                    }
                    Button("Clear Log", role: .destructive) {
                        bluetoothController.clearDebugLog()
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }
}

#Preview {
    NavigationStack {
        BluetoothLogView()
    }
}
