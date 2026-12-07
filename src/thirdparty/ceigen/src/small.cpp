#include "small.h"
#include <eigen/Eigen/Dense>
#include <eigen/Eigen/SVD>

using Matrix2d = Eigen::Matrix<ceigen_scalar, 2, 2>;
using Vector2d = Eigen::Matrix<ceigen_scalar, 2, 1>;
using Matrix3d = Eigen::Matrix<ceigen_scalar, 3, 3>;
using Vector3d = Eigen::Matrix<ceigen_scalar, 3, 1>;
using Matrix4d = Eigen::Matrix<ceigen_scalar, 4, 4>;
using Vector4d = Eigen::Matrix<ceigen_scalar, 4, 1>;

extern "C"
{
    void ceigen_computeInverseWithCheck4d(const ceigen_scalar (*mat)[16], ceigen_scalar (*inv)[16], bool *invertible)
    {
        Eigen::Map<const Matrix4d> m(*mat);
        Eigen::Map<Matrix4d> inverse(*inv);
        m.computeInverseWithCheck(inverse, *invertible);
    }

    void ceigen_computeInverseWithCheck3d(const ceigen_scalar (*mat)[9], ceigen_scalar (*inv)[9], bool *invertible)
    {
        Eigen::Map<const Matrix3d> m(*mat);
        Eigen::Map<Matrix3d> inverse(*inv);
        m.computeInverseWithCheck(inverse, *invertible);
    }

    void ceigen_computeInverseWithCheck2d(const ceigen_scalar (*mat)[4], ceigen_scalar (*inv)[4], bool *invertible)
    {
        Eigen::Map<const Matrix2d> m(*mat);
        Eigen::Map<Matrix2d> inverse(*inv);
        m.computeInverseWithCheck(inverse, *invertible);
    }

    void ceigen_computeLogOnEigenValues2d(const ceigen_scalar (*mat)[4], ceigen_scalar (*out)[4])
    {
        using Matrix2d = Eigen::Matrix<ceigen_scalar, 2, 2>;
        using Vector2d = Eigen::Matrix<ceigen_scalar, 2, 1>;

        Eigen::Map<const Matrix2d> m(*mat);
        Eigen::Map<Matrix2d> r(*out);

        Eigen::SelfAdjointEigenSolver<Matrix2d> es(m);

        Matrix2d U = es.eigenvectors();
        Vector2d D = es.eigenvalues();

        const ceigen_scalar eps = 1e-12;
        D = D.cwiseMax(eps);

        Vector2d logD = D.array().log();

        r = U * logD.asDiagonal() * U.transpose();

    }

    // Compute two 2x2 matrices for eigenvectors and eigenvalues.
    // First matrix is a square matrix where each column is an eigenvector.
    // Second matrix is diagonal matrix where each element is an eigenvalue.
    void ceigen_computeEigenValuesAndEigenVectors2d(const ceigen_scalar (*mat)[4], ceigen_scalar (*eigenvectors)[4], ceigen_scalar (*eigenvalues)[4])
    {
        Eigen::Map<const Matrix2d> m(*mat);
        Eigen::Map<Matrix2d> vectors(*eigenvectors);
        Eigen::Map<Matrix2d> values(*eigenvalues);

        Eigen::SelfAdjointEigenSolver<Matrix2d> es(m);

        vectors = es.eigenvectors();

        Vector2d evals = es.eigenvalues();
        values = evals.cwiseSqrt().asDiagonal();
    }

    // Compute two 3x3 matrices for eigenvectors and eigenvalues.
    // First matrix is a square matrix where each column is an eigenvector.
    // Second matrix is diagonal matrix where each element is an eigenvalue.
    void ceigen_computeEigenValuesAndEigenVectors3d(const ceigen_scalar (*mat)[9], ceigen_scalar (*eigenvectors)[9], ceigen_scalar (*eigenvalues)[9])
    {
        Eigen::Map<const Matrix3d> m(*mat);
        Eigen::Map<Matrix3d> vectors(*eigenvectors);
        Eigen::Map<Matrix3d> values(*eigenvalues);

        Eigen::SelfAdjointEigenSolver<Matrix3d> es(m);

        vectors = es.eigenvectors();

        Vector3d evals = es.eigenvalues();

        evals = evals.cwiseMax(0.0);
        values = evals.cwiseSqrt().asDiagonal();
    }

    void ceigen_computeJacobiSVD2d(const ceigen_scalar (*M)[4], ceigen_scalar (*U)[4], ceigen_scalar (*S)[4], ceigen_scalar (*V)[4])
    {
        Eigen::Map<const Matrix2d> m(*M);
        Eigen::Map<Matrix2d> u(*U);
        Eigen::Map<Matrix2d> s(*S);
        Eigen::Map<Matrix2d> v(*V);

        Eigen::JacobiSVD<Matrix2d> svd(m, Eigen::ComputeFullU | Eigen::ComputeFullV);

        u = svd.matrixU();
        v = svd.matrixV();
        s = svd.singularValues().asDiagonal();
    }

    void ceigen_computeJacobiSVD3d(const ceigen_scalar (*M)[9], ceigen_scalar (*U)[9], ceigen_scalar (*S)[9], ceigen_scalar (*V)[9])
    {
        Eigen::Map<const Matrix3d> m(*M);
        Eigen::Map<Matrix3d> u(*U);
        Eigen::Map<Matrix3d> s(*S);
        Eigen::Map<Matrix3d> v(*V);

        Eigen::JacobiSVD<Matrix3d> svd(m, Eigen::ComputeFullU | Eigen::ComputeFullV);

        u = svd.matrixU();
        v = svd.matrixV();
        s = svd.singularValues().asDiagonal();
    }

    void ceigen_solveSymmetricLinearSystem4d(const ceigen_scalar (*mat)[16], const ceigen_scalar (*b)[4], ceigen_scalar (*x)[4])
    {
        Eigen::Map<const Matrix4d> m(*mat);
        Eigen::Map<const Vector4d> bVec(*b);
        Eigen::Map<Vector4d> xVec(*x);
        Eigen::LDLT<Matrix4d> solver(m);
        xVec = solver.solve(bVec);
    }

    void ceigen_eigenSolver3d(const ceigen_scalar (*mat)[9], ceigen_scalar (*eigenvalues)[3], ceigen_scalar (*eigenvectors)[9])
    {
        Eigen::Map<const Matrix3d> m(*mat);
        Eigen::Map<Vector3d> evals(*eigenvalues);
        Eigen::Map<Matrix3d> evecs(*eigenvectors);
        Eigen::SelfAdjointEigenSolver<Matrix3d> solver(m);
        evals = solver.eigenvalues();
        evecs = solver.eigenvectors();
    }

    void ceigen_svd3d(const ceigen_scalar (*mat)[9], ceigen_scalar (*U)[9], ceigen_scalar (*S)[3], ceigen_scalar (*V)[9])
    {
        Eigen::Map<const Matrix3d> m(*mat);
        Eigen::Map<Matrix3d> uMat(*U);
        Eigen::Map<Vector3d> sVec(*S);
        Eigen::Map<Matrix3d> vMat(*V);
        Eigen::JacobiSVD<Matrix3d> svd(m, Eigen::ComputeFullU | Eigen::ComputeFullV);
        uMat = svd.matrixU();
        sVec = svd.singularValues();
        vMat = svd.matrixV();
    }
}
