import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// Diagnostico real de LUMEN: metricas del motor y registro de LumenDiag.
// Se observa LumenDiag.shared directamente porque las entradas se publican desde
// DispatchQueue.main.async; state.diag es solo una referencia sin observacion.

struct DiagnosticsView: View {
    @EnvironmentObject private var state: LumenAppState
    @ObservedObject private var diag = LumenDiag.shared

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    metricsGrid
                    actionRow
                    entriesSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(LumenTheme.background)
            .navigationTitle("Diagnostico")
            .navigationBarTitleDisplayMode(.inline)
        }
        .tint(LumenTheme.accent)
    }

    // MARK: - Metricas

    private var columns: [GridItem] {
        [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10)
        ]
    }

    private var metrics: [LumenMetric] {
        let m = diag.metrics
        return [
            LumenMetric(id: "requests", label: "Peticiones", value: "\(m.networkRequests)"),
            LumenMetric(id: "failures", label: "Fallos", value: "\(m.networkFailures)"),
            LumenMetric(id: "extractions", label: "Extracciones", value: "\(m.playerExtractions)"),
            LumenMetric(id: "hls", label: "HLS", value: "\(m.hlsPlans)"),
            LumenMetric(id: "adaptive", label: "Adaptive", value: "\(m.adaptivePlans)"),
            LumenMetric(id: "muxed", label: "Muxed", value: "\(m.muxedPlans)"),
            LumenMetric(id: "retries", label: "Reintentos", value: "\(m.retries)"),
            LumenMetric(id: "stalls", label: "Atascos", value: "\(m.stallRecoveries)"),
            LumenMetric(id: "pip", label: "PiP", value: "\(m.pipStarts)"),
            LumenMetric(id: "latency", label: "Ultima latencia (ms)", value: "\(m.lastLatencyMS)")
        ]
    }

    private var metricsGrid: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(metrics) { metric in
                LumenMetricTile(metric: metric)
            }
        }
    }

    // MARK: - Acciones

    private var actionRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    state.runDiagnosticProbe()
                } label: {
                    Label("Probar extraccion", systemImage: "waveform.path.ecg")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(LumenTheme.accent)

                Button {
                    copyLog()
                } label: {
                    Label("Copiar log", systemImage: "doc.on.doc")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.bordered)
            }

            HStack(spacing: 10) {
                ShareLink(item: diag.export()) {
                    Label("Compartir", systemImage: "square.and.arrow.up")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.bordered)

                Button(role: .destructive) {
                    diag.clear()
                } label: {
                    Label("Borrar", systemImage: "trash")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.bordered)

                Spacer(minLength: 0)
            }

            Text("La prueba pide un video real, una busqueda y relacionados, y escribe cada resultado en el log. Sirve para saber que ruta funciona en tu red.")
                .font(.system(size: 11))
                .foregroundStyle(LumenTheme.textTertiary)
        }
        .controlSize(.small)
    }

    private func copyLog() {
        #if canImport(UIKit)
        UIPasteboard.general.string = diag.export()
        state.showToast("Log copiado")
        #else
        state.showToast("El portapapeles no esta disponible en esta plataforma")
        #endif
    }

    // MARK: - Entradas

    private var entriesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Eventos")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(LumenTheme.textPrimary)
                Spacer()
                Text("\(diag.entries.count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LumenTheme.textTertiary)
            }

            if diag.entries.isEmpty {
                LumenEmptyState(
                    icon: "list.bullet",
                    title: "Sin eventos",
                    message: "Aqui aparece cada peticion, extraccion de stream y cambio de calidad en cuanto ocurra."
                )
                .background(LumenTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: LumenTheme.corner, style: .continuous))
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(diag.entries) { entry in
                        Text("\(entry.timeLabel) [\(entry.category)] \(entry.message)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(entry.isError ? Color.red : LumenTheme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, 6)
                .background(LumenTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: LumenTheme.corner, style: .continuous))
            }
        }
    }
}

// MARK: - Tipos auxiliares

private struct LumenMetric: Identifiable {
    let id: String
    let label: String
    let value: String
}

private struct LumenMetricTile: View {
    let metric: LumenMetric

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(metric.value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundStyle(LumenTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(metric.label)
                .font(.system(size: 11))
                .foregroundStyle(LumenTheme.textSecondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(LumenTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: LumenTheme.corner, style: .continuous))
    }
}
