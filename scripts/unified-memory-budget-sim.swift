import Foundation

@main
struct UnifiedMemoryBudgetSimulationMain {
    static func main() {
        let receipt = UnifiedMemoryBudgetSimulation.runAll()
        print(UnifiedMemoryBudgetSimulation.jsonString(receipt))
        if !receipt.allPassed {
            exit(1)
        }
    }
}
