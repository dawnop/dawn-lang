cuda_tile.module @m {
  entry @rope_half_bf16(%arg0: tile<ptr<bf16>>, %arg1: tile<ptr<f32>>, %arg2: tile<ptr<f32>>, %arg3: tile<i32>, %arg4: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %3 = make_tensor_view %2, shape = [32, 17, 128], strides = [2176, 128, 1] : tensor_view<32x17x128xbf16, strides=[2176, 128, 1]>
    %4 = make_partition_view %3 : partition_view<tile=(1x32x64), padding_value = zero, tensor_view<32x17x128xbf16, strides=[2176, 128, 1]>, dim_map=[0, 1, 2]>
    %5, %6, %7 = get_tile_block_id : tile<i32>
    %8, %9, %10 = get_tile_block_id : tile<i32>
    %11, %12 = load_view_tko weak %4[%5, %9, %1] token=%0 : partition_view<tile=(1x32x64), padding_value = zero, tensor_view<32x17x128xbf16, strides=[2176, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x32x64xbf16>, token
    %13 = reshape %11 : tile<1x32x64xbf16> -> tile<32x64xbf16>
    %14 = ftof %13 rounding<nearest_even> : tile<32x64xbf16> -> tile<32x64xf32>
    %15 = constant <i32: 1> : tile<i32>
    %16, %17 = load_view_tko weak %4[%5, %9, %15] token=%0 : partition_view<tile=(1x32x64), padding_value = zero, tensor_view<32x17x128xbf16, strides=[2176, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> tile<1x32x64xbf16>, token
    %18 = reshape %16 : tile<1x32x64xbf16> -> tile<32x64xbf16>
    %19 = ftof %18 rounding<nearest_even> : tile<32x64xbf16> -> tile<32x64xf32>
    %20 = constant <i32: 0> : tile<i32>
    %21 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %22 = offset %21, %20 : tile<ptr<f32>>, tile<i32> -> tile<ptr<f32>>
    %23 = make_tensor_view %22, shape = [256, 64], strides = [64, 1] : tensor_view<256x64xf32, strides=[64, 1]>
    %24 = make_strided_view %23 : strided_view<tile=(32x64), traversal_strides=[1, 64], padding_value = zero, tensor_view<256x64xf32, strides=[64, 1]>, dim_map=[0, 1]>
    %25, %26, %27 = get_tile_block_id : tile<i32>
    %28 = constant <i32: 32> : tile<i32>
    %29 = muli %26, %28 : tile<i32>
    %30 = addi %29, %arg3 : tile<i32>
    %31, %32 = load_view_tko weak %24[%30, %20] token=%0 : strided_view<tile=(32x64), traversal_strides=[1, 64], padding_value = zero, tensor_view<256x64xf32, strides=[64, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<32x64xf32>, token
    %33 = constant <i32: 0> : tile<i32>
    %34 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %35 = offset %34, %33 : tile<ptr<f32>>, tile<i32> -> tile<ptr<f32>>
    %36 = make_tensor_view %35, shape = [256, 64], strides = [64, 1] : tensor_view<256x64xf32, strides=[64, 1]>
    %37 = make_strided_view %36 : strided_view<tile=(32x64), traversal_strides=[1, 64], padding_value = zero, tensor_view<256x64xf32, strides=[64, 1]>, dim_map=[0, 1]>
    %38, %39, %40 = get_tile_block_id : tile<i32>
    %41 = constant <i32: 32> : tile<i32>
    %42 = muli %39, %41 : tile<i32>
    %43 = addi %42, %arg3 : tile<i32>
    %44, %45 = load_view_tko weak %37[%43, %33] token=%0 : strided_view<tile=(32x64), traversal_strides=[1, 64], padding_value = zero, tensor_view<256x64xf32, strides=[64, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<32x64xf32>, token
    %46 = mulf %14, %31 rounding<nearest_even> : tile<32x64xf32>
    %47 = mulf %19, %44 rounding<nearest_even> : tile<32x64xf32>
    %48 = subf %46, %47 rounding<nearest_even> : tile<32x64xf32>
    %49 = mulf %14, %44 rounding<nearest_even> : tile<32x64xf32>
    %50 = mulf %19, %31 rounding<nearest_even> : tile<32x64xf32>
    %51 = addf %49, %50 rounding<nearest_even> : tile<32x64xf32>
    %52 = reshape %48 : tile<32x64xf32> -> tile<1x32x64xf32>
    %53 = assume div_by<16>, %arg4 : tile<ptr<f32>>
    %54 = make_tensor_view %53, shape = [32, 17, 128], strides = [2176, 128, 1] : tensor_view<32x17x128xf32, strides=[2176, 128, 1]>
    %55 = make_partition_view %54 : partition_view<tile=(1x32x64), padding_value = zero, tensor_view<32x17x128xf32, strides=[2176, 128, 1]>, dim_map=[0, 1, 2]>
    %56, %57, %58 = get_tile_block_id : tile<i32>
    %59 = constant <i32: 2> : tile<i32>
    %60 = muli %58, %59 : tile<i32>
    %61 = store_view_tko weak %52, %55[%5, %9, %60] token=%0 : tile<1x32x64xf32>, partition_view<tile=(1x32x64), padding_value = zero, tensor_view<32x17x128xf32, strides=[2176, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    %62 = reshape %51 : tile<32x64xf32> -> tile<1x32x64xf32>
    %63 = constant <i32: 2> : tile<i32>
    %64 = muli %58, %63 : tile<i32>
    %65 = constant <i32: 1> : tile<i32>
    %66 = addi %64, %65 : tile<i32>
    %67 = store_view_tko weak %62, %55[%5, %9, %66] token=%61 : tile<1x32x64xf32>, partition_view<tile=(1x32x64), padding_value = zero, tensor_view<32x17x128xf32, strides=[2176, 128, 1]>, dim_map=[0, 1, 2]>, tile<i32> -> token
    return
  }
}
