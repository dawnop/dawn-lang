cuda_tile.module @m {
  entry @rope_interleaved_f32_tail(%arg0: tile<ptr<f32>>, %arg1: tile<ptr<f32>>, %arg2: tile<ptr<f32>>, %arg3: tile<i32>, %arg4: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<f32>>
    %3 = make_tensor_view %2, shape = [4, 257, 64], strides = [16448, 64, 1] : tensor_view<4x257x64xf32, strides=[16448, 64, 1]>
    %4 = make_partition_view %3 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<4x257x64xf32, strides=[16448, 64, 1]>, dim_map=[0, 1, 2]>
    %5, %6, %7 = get_tile_block_id : tile<i32>
    %8, %9, %10 = get_tile_block_id : tile<i32>
    %11, %12, %13 = get_tile_block_id : tile<i32>
    %14, %15 = load_view_tko weak %4[%5, %9, %13] token=%0 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<4x257x64xf32, strides=[16448, 64, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x64x64xf32>, token
    %16 = reshape %14 : tile<1x64x64xf32> -> tile<64x64xf32>
    %17 = reshape %16 : tile<64x64xf32> -> tile<64x32x2xf32>
    %18 = extract %17[%1, %1, %1] : tile<64x32x2xf32> -> tile<64x32x1xf32>
    %19 = constant <i32: 1> : tile<i32>
    %20 = extract %17[%1, %1, %19] : tile<64x32x2xf32> -> tile<64x32x1xf32>
    %21 = constant <i32: 0> : tile<i32>
    %22 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %23 = offset %22, %21 : tile<ptr<f32>>, tile<i32> -> tile<ptr<f32>>
    %24 = make_tensor_view %23, shape = [512, 32], strides = [32, 1] : tensor_view<512x32xf32, strides=[32, 1]>
    %25 = make_strided_view %24 : strided_view<tile=(64x32), traversal_strides=[1, 32], padding_value = zero, tensor_view<512x32xf32, strides=[32, 1]>, dim_map=[0, 1]>
    %26, %27, %28 = get_tile_block_id : tile<i32>
    %29 = constant <i32: 64> : tile<i32>
    %30 = muli %27, %29 : tile<i32>
    %31 = addi %30, %arg3 : tile<i32>
    %32, %33 = load_view_tko weak %25[%31, %21] token=%0 : strided_view<tile=(64x32), traversal_strides=[1, 32], padding_value = zero, tensor_view<512x32xf32, strides=[32, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<64x32xf32>, token
    %34 = constant <i32: 0> : tile<i32>
    %35 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %36 = offset %35, %34 : tile<ptr<f32>>, tile<i32> -> tile<ptr<f32>>
    %37 = make_tensor_view %36, shape = [512, 32], strides = [32, 1] : tensor_view<512x32xf32, strides=[32, 1]>
    %38 = make_strided_view %37 : strided_view<tile=(64x32), traversal_strides=[1, 32], padding_value = zero, tensor_view<512x32xf32, strides=[32, 1]>, dim_map=[0, 1]>
    %39, %40, %41 = get_tile_block_id : tile<i32>
    %42 = constant <i32: 64> : tile<i32>
    %43 = muli %40, %42 : tile<i32>
    %44 = addi %43, %arg3 : tile<i32>
    %45, %46 = load_view_tko weak %38[%44, %34] token=%0 : strided_view<tile=(64x32), traversal_strides=[1, 32], padding_value = zero, tensor_view<512x32xf32, strides=[32, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<64x32xf32>, token
    %47 = reshape %32 : tile<64x32xf32> -> tile<64x32x1xf32>
    %48 = reshape %45 : tile<64x32xf32> -> tile<64x32x1xf32>
    %49 = mulf %18, %47 rounding<nearest_even> : tile<64x32x1xf32>
    %50 = mulf %20, %48 rounding<nearest_even> : tile<64x32x1xf32>
    %51 = subf %49, %50 rounding<nearest_even> : tile<64x32x1xf32>
    %52 = mulf %18, %48 rounding<nearest_even> : tile<64x32x1xf32>
    %53 = mulf %20, %47 rounding<nearest_even> : tile<64x32x1xf32>
    %54 = addf %52, %53 rounding<nearest_even> : tile<64x32x1xf32>
    %55 = cat %51, %54 dim = 2 : tile<64x32x1xf32>, tile<64x32x1xf32> -> tile<64x32x2xf32>
    %56 = reshape %55 : tile<64x32x2xf32> -> tile<64x64xf32>
    %57 = reshape %56 : tile<64x64xf32> -> tile<1x64x64xf32>
    %58 = assume div_by<16>, %arg4 : tile<ptr<f32>>
    %59 = make_tensor_view %58, shape = [4, 257, 64], strides = [16448, 64, 1] : tensor_view<4x257x64xf32, strides=[16448, 64, 1]>
    %60 = make_partition_view %59 : partition_view<tile=(1x64x64), padding_value = zero, tensor_view<4x257x64xf32, strides=[16448, 64, 1]>, dim_map=[0, 1, 2]>
    %61 = store_view_tko weak %57, %60[%5, %9, %13] token=%0 : tile<1x64x64xf32>, partition_view<tile=(1x64x64), padding_value = zero, tensor_view<4x257x64xf32, strides=[16448, 64, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    return
  }
}
