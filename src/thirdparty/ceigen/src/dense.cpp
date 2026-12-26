#include "dense.h"
#include <eigen/Eigen/Dense>

using DenseMatrix = Eigen::Matrix<ceigen_scalar, Eigen::Dynamic, Eigen::Dynamic>;
using Vector = Eigen::Matrix<ceigen_scalar, Eigen::Dynamic, 1>;

struct CEigenFactorizedDenseMatrix {
    Eigen::LDLT<DenseMatrix> inner;
    explicit CEigenFactorizedDenseMatrix(const DenseMatrix& mat) : inner(mat) {}
};

extern "C" {
void ceigen_solveDenseLeastSquares(const ceigen_scalar* matA,
                                   const ceigen_scalar* b, ceigen_scalar* x,
                                   ceigen_index rows, ceigen_index cols) {
    Eigen::Map<const DenseMatrix> denseMatA(matA, rows, cols);
    Eigen::Map<const Vector> bVec(b, rows);
    Eigen::Map<Vector> xVec(x, cols);
    Eigen::LDLT<DenseMatrix> solver(denseMatA.transpose() * denseMatA);
    xVec = solver.solve(denseMatA.transpose() * bVec);
}

CEigenFactorizedDenseMatrix*
ceigen_factorizeSymmetricDenseMatrix(const ceigen_scalar* mat,
                                     ceigen_index size) {
    Eigen::Map<const DenseMatrix> denseMat(mat, size, size);
    return new CEigenFactorizedDenseMatrix(denseMat);
}

void ceigen_solveWithFactorizedDenseMatrix(
    const CEigenFactorizedDenseMatrix* solver, const ceigen_scalar* b,
    ceigen_scalar* x, ceigen_index size) {
    Eigen::Map<const Vector> bVec(b, size);
    Eigen::Map<Vector> xVec(x, size);
    xVec = solver->inner.solve(bVec);
}

void ceigen_destroyFactorizedDenseMatrix(CEigenFactorizedDenseMatrix* solver) {
    delete solver;
}
}
